# iShare

A Mac-native file manager for iPhones: browse, copy, move, rename, and delete files
on a connected device through a Finder-like UI.

## Language

**Transfer**:
One queued file operation (download, upload, move, delete, new folder) with its own state and progress.
_Avoid_: job, task, copy job

**Conflict policy**:
What the engine does when a destination name already exists: overwrite, keep both (`file (2).ext`), or skip.
_Avoid_: collision handling, merge strategy

**Device**:
One physical iPhone/iPad, identified by its UDID.
_Avoid_: phone, handset, target

**Pairing**:
The trusted relationship between this Mac and a Device, established once over USB and
managed by the OS (usbmuxd).
_Avoid_: trust, handshake

**Root**:
A top-level file-access window on a Device — the media sandbox, or one app's container.
_Avoid_: volume, mount, sandbox

**Channel**:
An open file-access connection to one Root; every file operation flows through a Channel.
_Avoid_: session, connection, client

**Entry**:
One name in a Channel listing: its path, kind (file or directory), size, and mtime.
_Avoid_: item, node, object

**VendContainer**:
The per-app sandbox root house_arrest creates for an app that enables File Sharing.
_Avoid_: vend documents, app folder

**Transfer**:
A queued operation (copy, move, delete, create) with progress and cancellation.
_Avoid_: job, task, operation

**Bookmark**:
A user-saved folder path, persisted between launches and listed in the sidebar and
Bookmarks menu for one-click navigation.
_Avoid_: favorite, pin, saved folder

**Shortcut**:
A friendly-named alias under the device entry that opens a fixed device folder
(Photos → /DCIM).
_Avoid_: pinned folder, quick link

**Conflict**:
A destination Entry that already exists; resolved by policy, never silently overwritten.
_Avoid_: collision, overwrite
