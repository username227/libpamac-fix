/*
 * Pamac-Fix shared update coordinator D-Bus API.
 *
 * RequestCheck returns immediately. CheckFinished delivers the result when
 * the single direct-check worker exits. No long-running D-Bus method calls
 * or extended proxy timeouts are required.
 */
namespace Pamac {
	[DBus (name = "org.manjaro.pamac.UpdateCoordinator1")]
	public interface UpdateCoordinator : Object {
		// running=true: join/wait for the check_id's CheckFinished signal.
		// running=false: status and updates are the completed cached result.
		// Only the /etc/pamac.conf default profile is currently supported.
		public abstract void request_check (string profile, bool force,
			out bool running, out uint64 check_id, out int status,
			out string[] updates) throws DBusError, IOError;

		// Non-starting check for read-only clients. If no worker or valid
		// cached result exists, available=false; NEVER starts discovery.
		public abstract void try_join (string profile,
			out bool available, out bool running, out uint64 check_id,
			out int status, out string[] updates) throws DBusError, IOError;

		// Fence independent GTK/CLI read-only checks against intervening
		// transactions and other checks before publishing an authoritative
		// default-profile snapshot to all listeners (including the tray).
		public abstract uint64 begin_external_check () throws DBusError, IOError;
		public abstract bool publish_external_check (uint64 epoch,
			string[] updates, string[] repo_aur_updates) throws DBusError, IOError;

		// After a package-changing operation, invalidate and launch (or queue)
		// one fresh shared check. Never keep an old tray state indefinitely.
		public abstract void recheck_after_transaction () throws DBusError, IOError;

		// A package operation is one continuous lifecycle: notify listeners
		// at its start and publish its result at completion. No separate
		// post-transaction discovery worker is required.
		public abstract uint64 begin_transaction () throws DBusError, IOError;
		public abstract void finish_transaction (uint64 transaction_id,
			bool success, bool full_default_upgrade) throws DBusError, IOError;

		public abstract void invalidate () throws DBusError, IOError;

		public abstract bool get_transaction_active () throws DBusError, IOError;

		public signal void transaction_started ();
		public signal void transaction_finished (bool success, bool full_default_upgrade);

		public signal void check_started (string profile, uint64 check_id);
		public signal void check_progress (string profile, uint64 check_id,
			string package_name, uint current, uint total, string phase);
		// A stalled worker remains owned by the coordinator, never killed
		// while Git or other children may still be touching AUR sources.
		public signal void check_stalled (string profile, uint64 check_id);
		public signal void check_finished (string profile, uint64 check_id,
			int status, string[] updates);
	}
}

