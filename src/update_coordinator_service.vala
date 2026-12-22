/*
 * Pamac-Fix single-flight update coordinator.
 *
 * The original pamac-checkupdates direct path remains the only update
 * discovery worker. The coordinator owns exactly one subprocess, coalesces
 * matching requests and broadcasts its result. Unlike the earlier prototype,
 * no Database or Transaction objects run in the session D-Bus service.
 *
 * A synchronous D-Bus RequestCheck only starts/joins a job. It NEVER waits
 * for VCS discovery; CheckFinished delivers results asynchronously.
 */
namespace Pamac {
	[DBus (name = "org.manjaro.pamac.UpdateCoordinator1")]
	public class UpdateCoordinatorService : Object {
		// Server-side class accepts the authenticated D-Bus sender as an
		// implicit argument. The client interface/wire signatures stay intact.
		public signal void transaction_started ();
		public signal void transaction_finished (bool success, bool full_default_upgrade);
		public signal void check_started (string profile, uint64 check_id);
		public signal void check_progress (string profile, uint64 check_id, string package_name,
			uint current, uint total, string phase);
		public signal void check_stalled (string profile, uint64 check_id);
		public signal void check_finished (string profile, uint64 check_id, int status, string[] updates);

		const uint OWNER_POLL_SECONDS = 5;
		HashTable<string, string> transaction_owners = new HashTable<string, string> (str_hash, str_equal);
		DBusConnection? session_bus;
		Config config;
		uint owner_poll_source = 0;
		bool abandoned_pending = false;
		bool overlapping_transactions = false;
		string last_defer_reason = "";

		internal void monitor_owners (DBusConnection conn) {
			session_bus = conn;
			conn.signal_subscribe ("org.freedesktop.DBus", "org.freedesktop.DBus",
				"NameOwnerChanged", "/org/freedesktop/DBus", null, DBusSignalFlags.NONE,
				(connection, sender_name, object_path, interface_name, signal_name, parameters) => {
					string name, old_owner, new_owner;
					parameters.get ("(sss)", out name, out old_owner, out new_owner);
					if (name.has_prefix (":") && new_owner == "") {
						owner_disappeared (name);
					}
				});
		}

		private void owner_disappeared (string owner) {
			var iter = HashTableIter<string, string> (transaction_owners);
			unowned string id;
			unowned string recorded_owner;
			while (iter.next (out id, out recorded_owner)) {
				if (recorded_owner == owner) {
					message ("Pamac transaction %s owner %s disconnected", id, owner);
					iter.remove ();
					abandoned_pending = true;
				}
			}
		}

		private void log_deferred (string reason) {
			if (last_defer_reason != reason) {
				message ("Pamac update check deferred: %s", reason);
				last_defer_reason = reason;
			}
		}

		private void validate_owners () {
			if (session_bus == null) {
				return;
			}
			// Reconcile even if NameOwnerChanged was missed. A bus error is
			// NOT proof of disconnection.
			foreach (unowned string owner in transaction_owners.get_values ()) {
				try {
					Variant reply = session_bus.call_sync ("org.freedesktop.DBus",
						"/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner",
						new Variant ("(s)", owner), new VariantType ("(b)"),
						DBusCallFlags.NONE, 1000, null);
					bool alive;
					reply.get ("(b)", out alive);
					if (!alive) {
						// Copy the name before removing entries from the table.
						string gone = owner;
						owner_disappeared (gone);
						break;
					}
				} catch (Error e) {
					log_deferred ("cannot validate transaction owner: " + e.message);
					break;
				}
			}
		}

		private bool recovery_safe () {
			config.reload ();
			if (File.new_for_path (Path.build_filename (config.db_path, "db.lck")).query_exists ()) {
				log_deferred ("pacman database lock held");
				return false;
			}
			// Ask the privileged daemon without activating it. A running but
			// idle daemon is not a package operation. Unknown state is unsafe.
			try {
				var system_bus = Bus.get_sync (BusType.SYSTEM);
				Variant reply = system_bus.call_sync ("org.manjaro.pamac.daemon",
					"/org/manjaro/pamac/daemon", "org.manjaro.pamac.daemon",
					"GetBusy", null, new VariantType ("(b)"),
					DBusCallFlags.NO_AUTO_START, 1000, null);
				bool busy;
				reply.get ("(b)", out busy);
				if (busy) {
					log_deferred ("privileged daemon still busy");
					return false;
				}
			} catch (DBusError.SERVICE_UNKNOWN e) {
				// No running privileged daemon.
			} catch (DBusError.NAME_HAS_NO_OWNER e) {
				// No running privileged daemon.
			} catch (Error e) {
				log_deferred ("cannot establish daemon state: " + e.message);
				return false;
			}
			if (config.support_aur) {
				string build_dir = config.aur_build_dir;
				if (Posix.geteuid () == 0) {
					build_dir = "/var/cache/pamac";
				} else if (build_dir == "/tmp" || build_dir == "/var/tmp") {
					build_dir = Path.build_filename (build_dir,
						"pamac-build-%s".printf (Environment.get_user_name ()));
				}
				var lock = new AurBuildLock (build_dir);
				if (lock.try_acquire () != 1) {
					log_deferred ("AUR source/build lock unavailable");
					return false;
				}
				lock.release ();
			}
			return true;
		}

		private bool poll_transactions () {
			validate_owners ();
			if (transaction_owners.size () != 0) {
				return true;
			}
			if (abandoned_pending) {
				if (checking || !recovery_safe ()) {
					return true;
				}
				abandoned_pending = false;
				transaction_active = false;
				overlapping_transactions = false;
				last_defer_reason = "";
				last_status = 103;
				invalidation_epoch++;
				completed_at = 0;
				message ("Pamac abandoned transaction recovered; requesting fresh update check");
				transaction_finished (false, false);
				try {
					recheck_after_transaction ();
				} catch (Error e) {
					warning ("Could not request recovery check: %s", e.message);
				}
			}
			owner_poll_source = 0;
			return false;
		}

		public bool get_transaction_active () throws DBusError, IOError {
			if (transaction_active) {
				validate_owners ();
				if (!abandoned_pending) {
					log_deferred ("transaction active");
				}
			}
			return transaction_active;
		}

		bool checking = false;
		bool stalled = false;
		bool transaction_active = false;
		uint64 current_transaction_id = 0;
		uint64 generation = 0;
		uint64 invalidation_epoch = 0;
		uint64 pending_epoch = 0;
		bool recheck_queued = false;
		uint watchdog_source = 0;
		int last_status = 103;
		string[] last_updates = {};
		string[] last_repo_aur_updates = {};
		int64 completed_at = 0;
		Subprocess? worker;
		FileMonitor? local_db_monitor;

		construct {
			// A repository refresh by pamac-checkupdates --direct can briefly
			// create/delete db.lck. Watching that lock wrongly invalidated
			// the worker's own successful check (100 -> 103). Instead watch
			// installed-package database entries: transactions create, remove
			// or rename entries in <DBPath>/local, while -Sy does not.
			// Other clients can also call Invalidate explicitly. The completed
			// result cache is deliberately limited to 30 seconds.
			config = new Config ("/etc/pamac.conf");
			var local_db = File.new_for_path (Path.build_filename (config.db_path, "local"));
			try {
				local_db_monitor = local_db.monitor_directory (FileMonitorFlags.WATCH_MOVES);
				local_db_monitor.changed.connect ((src, dst, event_type) => {
					switch (event_type) {
						case FileMonitorEvent.CREATED:
						case FileMonitorEvent.DELETED:
						case FileMonitorEvent.MOVED:
						case FileMonitorEvent.MOVED_IN:
						case FileMonitorEvent.MOVED_OUT:
						case FileMonitorEvent.RENAMED:
							// These indicate installed-package database changes,
							// not a sync-db refresh performed by our own checker.
							invalidation_epoch++;
							completed_at = 0;
							message ("Pamac update result invalidated: installed package database changed");
							break;
						default:
							break;
					}
				});
			} catch (Error e) {
				warning ("Could not monitor installed-package database: %s", e.message);
			}
		}

		private string[] copy_lines (string[] source) {
			string[] copy = {};
			foreach (unowned string line in source) {
				copy += line;
			}
			return copy;
		}

		public void invalidate () throws DBusError, IOError {
			invalidation_epoch++;
			completed_at = 0;
		}

		public uint64 begin_external_check () throws DBusError, IOError {
			if (transaction_active) {
				return 0;
			}
			// A token fences the future result against every package change,
			// other explicit refresh, or queued post-installation check.
			invalidation_epoch++;
			completed_at = 0;
			return invalidation_epoch;
		}

		public bool publish_external_check (uint64 epoch,
			string[] updates, string[] repo_aur_updates) throws DBusError, IOError {
			if (transaction_active || epoch == 0 || epoch != invalidation_epoch) {
				return false;
			}
			// Reject malformed/empty entries and ensure the repo/AUR profile
			// is truly a subset of the complete default-profile result.
			foreach (unowned string line in updates) {
				if (line.strip () == "") {
					return false;
				}
			}
			foreach (unowned string line in repo_aur_updates) {
				if (line.strip () == "") {
					return false;
				}
				bool found = false;
				foreach (unowned string full_line in updates) {
					if (line == full_line) {
						found = true;
						break;
					}
				}
				if (!found) {
					return false;
				}
			}
			// Fence older workers; their final callback may not replace this
			// newer verified snapshot.
			invalidation_epoch++;
			last_status = updates.length == 0 ? 0 : 100;
			last_updates = copy_lines (updates);
			last_repo_aur_updates = copy_lines (repo_aur_updates);
			completed_at = GLib.get_monotonic_time ();
			message ("Pamac external update result published: %u lines",
				(uint) updates.length);
			check_finished ("default", generation, last_status, copy_lines (last_updates));
			check_finished ("repo-aur", generation,
				repo_aur_status (last_status, last_repo_aur_updates),
				copy_lines (last_repo_aur_updates));
			return true;
		}

		// This is a state signal, not an update check. Invalidate any prior
		// snapshot but retain the tray's last-known icon/count while packages
		// are being prepared, downloaded, built and installed.
		public uint64 begin_transaction (BusName sender) throws DBusError, IOError {
			overlapping_transactions = overlapping_transactions || transaction_active;
			current_transaction_id++;
			transaction_owners.insert (current_transaction_id.to_string (), sender);
			message ("Pamac transaction %s started by %s", current_transaction_id.to_string (), sender);
			if (owner_poll_source == 0) {
				owner_poll_source = Timeout.add_seconds (OWNER_POLL_SECONDS, poll_transactions);
			}
			transaction_active = true;
			recheck_queued = false;
			invalidation_epoch++;
			completed_at = 0;
			transaction_started ();
			return current_transaction_id;
		}

		public void finish_transaction (uint64 transaction_id,
			bool success, bool full_default_upgrade, BusName sender) throws DBusError, IOError {
			string id = transaction_id.to_string ();
			if (!transaction_active || transaction_owners.lookup (id) != sender) {
				message ("Ignoring Pamac transaction completion %s from %s (not owner)", id, sender);
				return;
			}
			transaction_owners.remove (id);
			message ("Pamac transaction %s completed by %s: success=%s", id, sender, success.to_string ());
			invalidation_epoch++;
			completed_at = 0;
			recheck_queued = false;
			if (transaction_owners.size () != 0 || abandoned_pending) {
				// Never clear the busy state while another owner or an
				// abandoned operation may still be modifying package state.
				return;
			}
			transaction_active = false;
			last_defer_reason = "";
			bool verified_complete = success && full_default_upgrade && !overlapping_transactions;
			overlapping_transactions = false;
			if (owner_poll_source != 0) {
				Source.remove (owner_poll_source);
				owner_poll_source = 0;
			}
			transaction_finished (success, verified_complete);
			if (verified_complete) {
				// A complete default-profile sysupgrade just checked and
				// applied its selected repo/AUR/Flatpak upgrades. Reuse that
				// outcome directly instead of starting another VCS scan.
				// Keep the in-flight worker's ID intact until it exits;
				// otherwise its callback could leave checking stuck forever.
				if (!checking) {
					generation++;
				}
				last_status = 0;
				last_updates = {};
				last_repo_aur_updates = {};
				completed_at = GLib.get_monotonic_time ();
				check_finished ("default", generation, 0, {});
				check_finished ("repo-aur", generation, 0, {});
			} else {
				// A partial/custom/failed operation cannot prove zero updates.
				// Preserve the last-known icon; invalidate reuse of its cache.
				last_status = 103;
			}
		}

		// Explicit callers may still request a new check, but transaction
		// completion itself must never invoke this secondary worker.
		public void recheck_after_transaction () throws DBusError, IOError {
			if (transaction_active) {
				return;
			}
			invalidate ();
			if (checking) {
				// A transaction can finish while another worker still owns the
				// AUR source lock. Start exactly one new scan after it exits.
				recheck_queued = true;
				return;
			}
			bool running;
			uint64 check_id;
			int status;
			string[] updates;
			request_check ("default", true, out running, out check_id,
				out status, out updates);
		}

		private void finish_check (uint64 id, int status, string[] lines,
			string[] repo_aur_lines) {
			// Incoming array parameters are unowned in Vala. Use owned
			// local snapshots so an externally published result can safely
			// replace an older worker's result before broadcasting it.
			string[] final_lines = copy_lines (lines);
			string[] final_repo_aur_lines = copy_lines (repo_aur_lines);
			if (!checking || id != generation) {
				// A late callback from a worker already failed or was stopped.
				return;
			}
			if (watchdog_source != 0) {
				Source.remove (watchdog_source);
				watchdog_source = 0;
			}
			if (transaction_active) {
				// A pre-existing worker has been superseded by an ongoing
				// package operation. Never overwrite its visible progress.
				worker = null;
				checking = false;
				stalled = false;
				return;
			}
			if (pending_epoch != invalidation_epoch) {
				if (completed_at != 0 &&
					(last_status == 0 || last_status == 100)) {
					// An external GTK/CLI check published a newer complete
					// snapshot. Do not let an older worker overwrite it.
					status = last_status;
					final_lines = copy_lines (last_updates);
					final_repo_aur_lines = copy_lines (last_repo_aur_updates);
				} else if (status == 0 || status == 100) {
					message ("Pamac check result incomplete: state invalidated during check");
					status = 103;
				}
			}
			last_status = status;
			last_updates = copy_lines (final_lines);
			last_repo_aur_updates = copy_lines (final_repo_aur_lines);
			completed_at = (status == 0 || status == 100) ?
				GLib.get_monotonic_time () : 0;
			worker = null;
			checking = false;
			stalled = false;
			message ("Pamac shared update check finished: status %d, %u result lines",
				status, (uint) final_lines.length);
			check_finished ("default", id, status, copy_lines (final_lines));
			check_finished ("repo-aur", id,
				repo_aur_status (status, final_repo_aur_lines), copy_lines (final_repo_aur_lines));
			if (recheck_queued) {
				recheck_queued = false;
				Idle.add (() => {
					try {
						bool running;
						uint64 next_id;
						int next_status;
						string[] next_updates;
						request_check ("default", true, out running, out next_id,
							out next_status, out next_updates);
					} catch (Error e) {
						warning ("Could not start queued Pamac check: %s", e.message);
					}
					return false;
				});
			}
		}

		// A complete worker with Flatpak-only updates is a clean result
		// for an observer that intentionally excludes Flatpak.
		private int repo_aur_status (int status, string[] repo_aur_lines) {
			return status == 100 && repo_aur_lines.length == 0 ? 0 : status;
		}

		private bool has_newer_published_snapshot () {
			return checking && pending_epoch != invalidation_epoch &&
				completed_at != 0 &&
				(last_status == 0 || last_status == 100) &&
				GLib.get_monotonic_time () - completed_at < 30 * TimeSpan.SECOND;
		}

		// Read-only clients can reuse a running or recently finished job,
		// but must never initiate the standalone worker: that worker may
		// refresh pacman sync/files DBs, unlike native "checkupdates".
		public void try_join (string profile,
			out bool available, out bool running, out uint64 check_id,
			out int status, out string[] updates) throws DBusError, IOError {
			if (profile != "default" && profile != "repo-aur") {
				throw new IOError.NOT_SUPPORTED ("Unknown Pamac result profile");
			}
			check_id = generation;
			status = profile == "repo-aur" ?
				repo_aur_status (last_status, last_repo_aur_updates) : last_status;
			updates = copy_lines (profile == "repo-aur" ?
				last_repo_aur_updates : last_updates);
			available = false;
			running = false;
			if (transaction_active) {
				// Reject concurrent read-only checks rather than racing the
				// transaction with another VCS/source inspection.
				available = true;
				status = 103;
				updates = {};
				return;
			}
			if (has_newer_published_snapshot ()) {
				// An older worker is still exiting, but a newer GTK/CLI
				// snapshot has already been verified and broadcast.
				available = true;
				return;
			}
			if (checking) {
				available = true;
				running = !stalled;
				if (stalled) {
					status = 103;
					updates = {};
				}
				return;
			}
			if (completed_at != 0 &&
				(last_status == 0 || last_status == 100) &&
				GLib.get_monotonic_time () - completed_at < 30 * TimeSpan.SECOND) {
				available = true;
			}
		}

		public void request_check (string profile, bool force,
			out bool running, out uint64 check_id, out int status,
			out string[] updates) throws DBusError, IOError {
			if (profile != "default") {
				throw new IOError.NOT_SUPPORTED ("Only the default Pamac profile is supported");
			}
			check_id = generation;
			status = last_status;
			updates = copy_lines (last_updates);
			if (transaction_active) {
				if (!abandoned_pending) {
					log_deferred ("transaction active");
				}
				running = false;
				status = 103;
				updates = {};
				return;
			}
			if (!force && has_newer_published_snapshot ()) {
				running = false;
				return;
			}
			if (checking) {
				// A stalled worker remains tracked and MUST NOT be duplicated.
				// Clients receive incomplete status without waiting forever.
				running = !stalled;
				if (stalled) {
					status = 103;
					updates = {};
				}
				return;
			}
			if (!force && completed_at != 0 &&
				(last_status == 0 || last_status == 100) &&
				GLib.get_monotonic_time () - completed_at < 30 * TimeSpan.SECOND) {
				running = false;
				return;
			}

			generation++;
			check_id = generation;
			checking = true;
			stalled = false;
			pending_epoch = invalidation_epoch;
			running = true;
			status = 103;
			updates = {};
			check_started ("default", check_id);
			message ("Pamac shared update check started");

			try {
				// --direct bypasses the D-Bus client bridge. This is the tested
				// pre-coordinator checker, including its original flock rules.
				var proc = new Subprocess.newv (
					{"/usr/bin/pamac-checkupdates", "--direct", "--categorized"},
					SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_PIPE);
				worker = proc;
				uint64 id = check_id;

				// This diagnostic guard stops CLI clients waiting forever,
				// without terminating Git or dropping our AUR flock early.
				// Keep ownership of this worker until it really exits, even
				// after notifying waiting clients of incomplete status.
				watchdog_source = Timeout.add_seconds (120, () => {
					watchdog_source = 0;
					if (checking && id == generation) {
						stalled = true;
						warning ("Pamac shared check worker still running; preserving its AUR lock");
						check_stalled ("default", id);
						check_stalled ("repo-aur", id);
					}
					return false;
				});

				proc.communicate_utf8_async.begin (null, null, (obj, res) => {
					int finished_status = 103;
					string[] finished_lines = {};
					string[] finished_repo_aur_lines = {};
					try {
						string? output;
						string? diagnostics;
						proc.communicate_utf8_async.end (res, out output, out diagnostics);
						if (proc.get_if_exited ()) {
							int exit_code = proc.get_exit_status ();
							if (exit_code == 0 || exit_code == 100 ||
								exit_code == 101 || exit_code == 102) {
								finished_status = exit_code;
							}
						}
						if (output != null) {
							foreach (string line in output.split ("\n")) {
								if (line.length == 0) {
									continue;
								}
								// Internal worker output is classified at the
								// source. Never infer a category from display
								// text (replacement-package lines can resemble
								// Flatpak updates). Invalid protocol data must
								// not publish a complete result.
								bool repo_aur = line.has_prefix ("R\t") ||
									line.has_prefix ("A\t");
								bool flatpak = line.has_prefix ("F\t");
								if ((!repo_aur && !flatpak) || line.length <= 2) {
									warning ("Invalid classified update worker output");
									finished_status = 103;
									finished_lines = {};
									finished_repo_aur_lines = {};
									break;
								}
								string display_line = line.substring (2);
								finished_lines += display_line;
								if (repo_aur) {
									finished_repo_aur_lines += display_line;
								}
							}
						}
						if (diagnostics != null && diagnostics.strip () != "") {
							message ("Pamac check diagnostics: %s", diagnostics.strip ());
						}
						// A successful nonempty update check must return at
						// least one package line, and clear must return none.
						if ((finished_status == 100 && finished_lines.length == 0) ||
							(finished_status == 0 && finished_lines.length != 0)) {
							finished_status = 103;
						}
					} catch (Error e) {
						warning ("Pamac direct check failed: %s", e.message);
					}
					finish_check (id, finished_status, finished_lines,
					finished_repo_aur_lines);
				});
			} catch (Error e) {
				warning ("Could not start Pamac check worker: %s", e.message);
				finish_check (check_id, 103, {}, {});
				running = false;
				status = 103;
			}
		}
	}
}

int main (string[] args) {
	var loop = new MainLoop ();
	var coordinator = new Pamac.UpdateCoordinatorService ();
	Bus.own_name (BusType.SESSION,
		"org.manjaro.pamac.UpdateCoordinator1",
		BusNameOwnerFlags.NONE,
		(conn) => {
			try {
				coordinator.monitor_owners (conn);
				conn.register_object<Pamac.UpdateCoordinatorService> (
					"/org/manjaro/pamac/UpdateCoordinator1", coordinator);
			} catch (IOError e) {
				warning ("Could not register Pamac update coordinator: %s", e.message);
				loop.quit ();
			}
		},
		null,
		() => {
			warning ("Could not acquire Pamac update coordinator D-Bus name");
			loop.quit ();
		});
	loop.run ();
	return 0;
}

