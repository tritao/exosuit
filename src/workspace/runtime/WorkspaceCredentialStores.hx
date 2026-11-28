package workspace.runtime;

import haxe.io.Bytes;
import workspace.transport.RelayMachineEndpoint;

/** Where a machine's relay secrets are kept (`WorkspaceCredentialStores.locate`). */
enum RelayCredentialLocation {
	/** `EXOSUIT_RELAY_TEST_CREDENTIALS_DIR`: a directory a test owns. */
	TestDirectory(directory:String);

	/** macOS: files only this user can read, in exohost's own `credentials` folder. */
	PrivateFiles(directory:String);

	/** Windows Credential Manager, or the Secret Service on Linux. */
	OsStore;
}

/**
	Where relay secrets live: the machine bearer and the Noise static key exohost holds the machine socket with.

	- `EXOSUIT_RELAY_TEST_CREDENTIALS_DIR`, but only together with `EXOSUIT_RELAY_ALLOW_LOOPBACK_HTTP=1` (the local-Worker
	  development switch): a file store in that directory, so a test never touches the user's credential store.
	- macOS: a file store in exohost's `credentials` folder (mode 0700, files 0600). The login keychain trusts a program by
	  its code signature, and a self-built, ad-hoc-signed `hl` gets a new signature on every build, so each rebuild made
	  macOS ask for the login keychain password again. That trust also named the VM, not exohost: any bytecode `hl` ran
	  was trusted alike, so the keychain kept the secrets from other programs of this user little better than files only
	  this user can read do. `legacyKeychainReader` reads what an older build left in the keychain, without asking
	  (`RelayCredentialMigration`).
	- Windows and Linux: the OS credential store, which does not ask per program build.
**/
class WorkspaceCredentialStores {
	/** The keychain service older macOS builds stored relay secrets under; the OS store's service elsewhere. */
	public static inline final SERVICE:String = "com.exosuit.workspace-relay";

	/** The store for exohost's relay secrets; `privateDirectory` is the folder used on macOS (exohost's `credentials`). */
	public static function relay(privateDirectory:String):WorkspaceCredentialStore {
		return switch (current(privateDirectory)) {
			case TestDirectory(directory): new FileWorkspaceCredentialStore(directory);
			case PrivateFiles(directory): FileWorkspaceCredentialStore.privateIn(directory);
			case OsStore: new NativeWorkspaceCredentialStore();
		}
	}

	/** Which store `relay` uses, from the OS name and the two environment variables. */
	public static function locate(systemName:String, testDirectory:Null<String>, allowLoopbackHttp:Null<String>,
			privateDirectory:String):RelayCredentialLocation {
		if (testDirectory != null && testDirectory.length > 0 && allowLoopbackHttp == "1")
			return TestDirectory(testDirectory);
		if (systemName == "Mac")
			return PrivateFiles(privateDirectory);
		return OsStore;
	}

	/**
		Reads an account's secret from the keychain older macOS builds used, never asking the user: null when it holds
		none, an exception when reading it would need the user (the keychain password, an "Always Allow", a locked
		keychain). There is no reader (null) unless `relay` uses the private file store, so tests, Windows and Linux never
		look in a keychain.
	**/
	public static function legacyKeychainReader(privateDirectory:String):Null<String->Null<Bytes>> {
		return switch (current(privateDirectory)) {
			case PrivateFiles(_): NativeWorkspaceCredentialStore.readWithoutAsking;
			case _: null;
		}
	}

	/** Whether `relay` uses the macOS private file store, where a secret that is not found is really gone. */
	public static function usesPrivateFiles(privateDirectory:String):Bool
		return switch (current(privateDirectory)) {
			case PrivateFiles(_): true;
			case _: false;
		}

	/** The account under which a workspace's machine bearer is stored. */
	public static function machineAccount(endpoint:RelayMachineEndpoint):String
		return "relay:" + endpoint.origin + "/machine/" + endpoint.machineId;

	/** The account under which the Noise static private key of relay id `machineId` is stored. */
	public static function noiseAccount(machineId:String):String
		return "noise-static:" + machineId;

	static function current(privateDirectory:String):RelayCredentialLocation
		return locate(Sys.systemName(), Sys.getEnv("EXOSUIT_RELAY_TEST_CREDENTIALS_DIR"), Sys.getEnv("EXOSUIT_RELAY_ALLOW_LOOPBACK_HTTP"),
			privateDirectory);
}
