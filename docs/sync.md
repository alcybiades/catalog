# Catalog Cloud

Keeps chosen workspaces the same on all of a person's devices. It's off until
someone signs in, and nothing else in Catalog needs it. The server is a
separate project; this page is about the Mac side.

## What people see

**Catalog ▸ Catalog Cloud…** and the workspace switcher open one window
(`CloudFlow`, `CloudView`): sign in with Google, name an organization, choose
a folder (or start an empty one), and watch the first sync. After that it
lists organizations and their workspaces, with each one's state, and brings
workspaces made on another device to this Mac.

- The switcher shows a small symbol only while a workspace is sending,
  receiving, offline or in need of a decision.
- Stopping sync or signing out leaves every file where it is.
- If more than half of a workspace's files (and more than 50), or all of them
  (and more than 3), go missing here, nothing is removed elsewhere until the
  person chooses **Remove Everywhere** or **Put Back**.
- Files deleted on another device go to this Mac's Trash.
- Hidden files, aliases and links don't sync. The icon and colour are per Mac.
- `/`, `/Users`, a home folder and `~/Library` are refused as a workspace; a
  folder in iCloud Drive gets a warning.

## How it works

`Sources/Catalog/Sync/Core` needs only Foundation and runs on Linux too.

- `SyncEngine` compares three trees: what this Mac and the server last agreed
  on, the folder now, and the server now. `SyncMerge` works out the tree both
  should have; `SyncTreePlan` turns that into ordered steps for each side.
- The server settles conflicts: text edits are merged, otherwise both are kept.
- Every change set is stored before it's sent and sent again unchanged after a
  lost reply. New files are downloaded aside (`.catalog-sync` in the folder)
  and moved into place whole.
- `SyncStateStore` keeps the state in `Application Support/Catalog/Sync`. A
  different folder at the same place starts afresh, so nothing in it counts
  as deleted.

`FolderSync` runs the engine for one workspace: three seconds after the folder
goes quiet (20 at most), and when the server reports a change. `CloudStore`
holds the session (in the Keychain) and the account, and listens to the
server's event stream while Catalog is active, asking once a minute otherwise.

## Building with it

The server's address and Google's client ID aren't in the repository. Give
them to `make`, or keep them in `cloud.mk`, which git ignores:

```make
CLOUD_URL = https://…
GOOGLE_CLIENT_ID = ….apps.googleusercontent.com
```

A client of type "iOS" needs nothing more. For a "Desktop app" client add
`GOOGLE_CLIENT_TYPE = desktop` and `GOOGLE_CLIENT_SECRET`. A build without
`CLOUD_URL` has no Catalog Cloud; one without a client ID says so at sign-in.

`make preview` builds `dist/Catalog Preview.app`, which runs beside the
installed Catalog with its own settings, chats and workspaces.

## Checking it

- `make test-sync` (part of `make test`): the engine against the stand-in
  server, with failures at every request and random changes on two devices.
  `CATALOG_SYNC_SERVER=http://…` runs it against a real server in its
  development sign-in mode; `CATALOG_SYNC_SEED=N` repeats one random run.
- `make sync-stand-in`, then `.build/tests/sync-stand-in 8791` serves the
  stand-in on this Mac (`STAND_IN_DELAY=0.4` slows it). A test-mode instance
  uses it with `CATALOG_CLOUD_URL=http://127.0.0.1:8791` and
  `CATALOG_CLOUD_TEST_USER=artist@example.com`; an address that starts with
  `stranger` isn't invited.
- `--cloud-script file` (test mode) runs the window's steps and captures it;
  the commands are listed in `CloudScripting.swift`.

Test runs move files deleted elsewhere to `Removed by Sync` in their own
support folder, never the Trash.

## Not done yet

- Signing in with a real Google client has not been tried.
- Inviting people, roles, and version history have no interface.
- Builds are signed ad hoc, so macOS may ask about the Keychain item again
  after each new build.
