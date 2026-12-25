<div align="center">

# Immich Relocator

</div>

Immich Relocator (formerly immich-migrate-to-external-library) can relocate all your pictures & videos from the Immich internal folder to one or more External Libraries of your choice and update the Immich database accordingly, so that you do not lose albums, stacks, faces, tags, etc.

### FEATURES:
- Relocate all pics & videos to a Single or Multiple External Libraries you choose (up to one per Immich user).
- Storage Template Migration job: can run an unattended template migration right before relocating to external library/ies.
- Folder Restructure: further tidy up the final folder structure.
- Pseudo UserShared: change the ownership of selected files, so that you can set a shared External Library for you and your partner (our attempt to overcome the limitations of Partner Sharing, which only allows sharing all or nothing).
- Cron: set-and-forget scheduled relocations at the day/time you desire.
- DB Backups: create a copy of your database before modifying it.
- Immich doesn't break: even if your files have been relocated to an entirely different location, it's like nothing has changed for Immich.
- Duplicate prevention: no duplicates and no re-uploads after relocation, even with sync enabled on the Immich mobile app.
- Never lose albums, stacks, faces, tags, etc after relocation.
- Safe mode: use `--dry-run` and `--dry-run --full` to estimate how many files would relocate without actually making any changes to your Immich.
- Partial Relocation: use `--limit N` to relocate only a pre-determined portion of your files.
- Every single feature is optional. You can easily configure Immich Relocator the way you like it.


### BENEFITS OF RELOCATING YOUR FILES TO AN EXTERNAL LIBRARY
- Condense your files into one place: only in the external library (instead of split between external and Immich's internal `upload` or `library` folders). 
- Post-process all your pictures and videos comfortably from a single place using the desktop DAM of your choice (e.g. digiKam, Lightroom, etc.), pointing to the external library.
- Prevent accidental issues by optionally setting up your Immich access to the external library as read only. Edit via desktop DAM, and browse remotely via Immich clients.
- Overcome Storage Template limitations and keep your files **always** in a neat structure, eliminating the need to run the Storage Template Migration job manually via the Immich GUI. Immich Relocator, can automate it.

---

## Table of Contents
- [The Technical Stuff](#the-technical-stuff)
- [Prerequisites](#prerequisites)
- [How to Install & Configure](#how-to-install--configure)
- [Docker Compose Deployment (Optional)](#docker-compose-deployment-optional)
- [How to Use Immich Relocator](#how-to-use-immich-relocator)
- [Restoring from a Database Backup](#restoring-from-a-database-backup)
- [Storage Template Migration job (Optional)](#storage-template-migration-job-optional)
- [Folder Restructure (Optional)](#folder-restructure-optional)
- [Pseudo UserShared - For the Immich Partner (Optional)](#pseudo-usershared---for-the-immich-partner--optional)
- [Troubleshooting](#troubleshooting)
- [Unattended / Cron usage](#unattended--cron-usage)

---

<br>

<div align="center">

## The Technical Stuff

</div>

### What does Immich Relocator actually do?

- Relocates non-hidden files from the upload or library directories into one or more permanent external libraries.
- Updates the Immich database (originalPath, libraryId, isExternal, optionally ownerId) so Immich continues serving the files as if nothing changed.
- Preserves the original SHA-1 content checksum, so clients' bulk-upload-check still matches and no re-upload is triggered.
- Prevents duplicate relocations (`mv -n`)
- Preserves the original filename.
- `--dry-run`  and `--dry-run --full` modes show exactly what would relocate before any relocation/UPDATE happens.
- File-level locking prevents concurrent runs from corrupting state.
- `NOT EXISTS` guard against the `(ownerId, libraryId, checksum)` UNIQUE constraint, so that content-duplicates already in the external library are skipped cleanly instead of aborting and leaving a half-relocated state.
- Restores the moved file to the source location if the DB UPDATE skips it (no leaked files).
- Per-file progress + final summary counters.
- Optionally runs a Storage Template Migration job before relocation.
- Optionally restructures the folder layout (e.g. from `library/John/2026/Album/` to `Album/John/`).
- Removes empty folders from the `/immich/library` folder after relocation.
- Creates a timestamped Postgres backup before touching anything.
- Supports any number of External Libraries and an optional shared External Library.

### What it does NOT do

- It does **not** delete your original files, it relocates them. But if you want a copy, back them up first.
- It does **not** re-encode, transcode, or modify media content.
- It does **not** relocate thumbnails, face data, or smart-search embeddings (those are regenerated by Immich automatically).
- It does **not** deduplicate across different external libraries (same photo in shared + personal = two copies, by Immich design).
- It does not relocate files in trashed assets (`deletedAt IS NOT NULL`).
- It does not relocate already-external assets (`libraryId IS NOT NULL`).


---

<br>
<div align="center">

## Prerequisites

</div>


| #   | Requirement                                                                                                      | How to verify                                                        |
| --- | ---------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------- |
| 1   | Immich is fully up and running                                                                                   | `docker compose ps` in your Immich folder shows all containers green |
| 2   | Bash 4+ and Docker on the host                                                                                   | `bash --version`, `docker --version`                                 |
| 3   | At least one external library created in Immich (optionally one per user, and one shared)     | Administration → Libraries → Add                                     |
| 4   | The external library mount paths exist and are writable by the host user running the script                      | `ls -la /mnt/your/ext/library/path`                                  |
| 5   | A symlink from the Immich container's upload path to the host mount                                              | `ls -l /path/to/symlink` (should point to the host mount)            |
| 6   | Optional: An Immich API key with `job.create` and `queue.read` permissions (for Storage Template Migration only) | Create in: Administration → API Keys                                 |

---

<br>
<div align="center">

## How to Install & Configure

</div>


### How to Install
ℹ In these examples we will use Debian-specific commands, please adjust according to your OS.

Clone the Immich Relocator repository:
```bash
git clone https://github.com/bihius/immich-relocator.git
```

### Configure the script via `.env` file
Create your `.env` file:
```bash
cd ~/immich-relocator
cp .env.example .env
nano .env
```

Fill in every non-optional value present in the `.env.example` template. Follow the comments present in the file to see where to find the values of each variable and how to enable any optional feature.

### Create a symlink that points to your docker location
The easiest way to do this is to run the script for the first time using the `--dry-run` flag and follow the instructions about how to create the symlink:
```bash
./relocator.sh --dry-run
# If it errors with "Symlink ... not found. Create it: sudo ln -s ..."
# Run the suggested command as shown, then re-run --dry-run to confirm it works
```
The command will look something like:
```bash
sudo ln -s /mnt/path/to/your/immich/folder /immich/internal/path/
```
This is needed for the first time only, and it is the only time you will need to use `sudo`.



## Docker Compose Deployment (Optional)

Docker Compose packages the same host-based scripts without changing them. Copy `.env.example` to `.env`, fill it in, and uncomment the path mounts in `docker-compose.yml`. Each host path must be mounted at the identical path inside the container. This keeps database `originalPath` values and `docker compose` references valid.

Build and run one-shot commands:
```bash
docker compose build
docker compose run --rm immich-relocator --dry-run
docker compose run --rm immich-relocator --dry-run --full
docker compose run --rm immich-relocator --limit 100
docker compose run --rm immich-relocator --full
```
The image defaults to `--dry-run`. The last command omits `--dry-run`, so it performs a full relocation; use `--limit N` for a bounded full run.

For scheduled mode, set `CRON_SCHEDULE` to five cron fields (for example `0 3 * * *`), change `restart` to `"unless-stopped"`, and uncomment `command: []` so the entrypoint receives no arguments. Then run `docker compose up -d`.

> [!WARNING]
> Mounting `/var/run/docker.sock` gives the container root-equivalent control over the host Docker daemon. Protect this deployment and its `.env` file.

---

<br>
<div align="center">

## How to use Immich Relocator

</div>



### Usage: flags and full run modes

The script runs with a simple `./relocator.sh` command, but you have the option to use some optional flags:

| Flag               | Description                                                                                                                                                       |
| ------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `--help`           | Print help text.                                                                                                                                                  |
| `--dry-run`        | Count only. Prints total files that would relocate if running the script again using no flags. Immich server is never stopped. Zero changes to files or database. |
| `--dry-run --full` | Runs Storage Template Migration job (if API key set), then prints detailed per-file report. No files are relocated, server is never stopped.                      |
| `--template-only` | Runs only the Storage Template Migration job, then exits. Server is never stopped, no DB backup, no relocation. Requires `IMMICH_API_KEY`. Cannot be combined with `--dry-run`. |
| *No flag*          | Full relocation: Storage Template Migration job (if API key set) → stop server → backup DB → relocate → restart server                                            |
| `--limit N`        | Relocate files, but process only the first N files (useful for very large libraries). Re-run to continue where it left off.                                       |
| `--verbose`        | Relocate files and log every single file processed (not just the summary).                                                                                        |

#### The `--dry-run` and `--dry-run --full` flags. Start with these!
```bash
./relocator.sh --dry-run
```
This prints a single number: how many files would be relocated. Zero changes to files or database.
In most cases this should be enough to get an idea of how many files would be relocated, but run it again paired with the `--full` flag for a more detailed picture:
```bash
./relocator.sh --dry-run --full
```
The `--full` flag will make sure that a Storage Template Migration job runs before counting how many files would relocate (but only if you've set an API key). Then a detailed per-file report will be printed. Your files will still **not** be relocated at this stage.
  
#### Relocate
If everything looks good to you, run the relocator:
```bash
./relocator.sh
```

#### The `--limit` flag
But wait... to be extra safe, limit the amount of files that will relocate during your first run:
```
./relocator.sh --limit 1000
```
The command above limits the script to relocate only up to 1000 files (pictures or videos). This is useful for relocating a large library in batches, and for testing a small sample while configuring the `.env` file for the first time (e.g. `./relocator.sh --limit 2` will only relocate 2 files).


---

<br>
<div align="center">

## Restoring from a Database Backup

</div>


If something goes wrong:
```bash
# Stop Immich
cd $COMPOSE_DIR && docker compose stop immich-server

```

Double-check where the files are. 
In case of issues, the script should automatically move the files back to their original location (Immich internal "upload" folder), but if for whatever reason this did not happen, move the files manually back to their source.

Then:
```bash
# Restore
docker exec -i immich_postgres psql -U postgres immich < ~/immich-relocator/db-backups/immich_backup_YYYYMMDD_HHMM.sql

# Start Immich
docker compose up -d immich-server
```

---

<br>
<div align="center">

## Storage Template Migration job (Optional)

</div>


Immich Relocator can run a Storage Template Migration job right before relocating your files, so that the folder structure is in its neatest form at the final destination.

You can use any Storage Template you like, and you can enable this feature in a few easy steps:

1 - Create an API key via Immich GUI: Account Settings -> API Keys -> New API Key. And add the following permissions:
```
job.create
queue.read
```

2 - Paste the key into the `IMMICH_API_KEY` variable within the `.env` file: 
```bash
IMMICH_API_KEY="add-your-api-key-here"
```

Done.

Run only the Storage Template Migration job, then exit (no relocation, server stays up, no DB backup). Requires `IMMICH_API_KEY`; cannot be combined with `--dry-run`. Useful from cron:
```bash
./relocator.sh --template-only
```


---

<br>
<div align="center">

## Folder Restructure (Optional)

</div>


> [!NOTE]
> This feature depends on:
> - Multi External Libraries are enabled (EXTERNAL_LIBRARIES_COUNT is bigger than 1)
> - Storage Template Migration job feature is enabled (you added a correct API key in relevant block)

Immich Relocator can reorganise your final folder structure just before relocating files to the external library.

This requires a combination of:
- Storage Template Migration: so that the files are arranged in a predictable structure before relocation.
- Regex: this is a hardcoded value present in the script, so it cannot be altered by the user.

Unless you modify the `core.sh` script, if you decide to use the Folder Restructure feature, your files will assume the following folder structure once they have reached their final destination:

```
External Library
|_ 2023-02 - Japan
|__ Joe
|___ Sony a7-IV
|____ 20230201-081423.jpg
|___ Motorola Razr70Ultra
|____ 20230206-102423.jpg
|_ 2024-05 - New York
|__ Joe
|___ Sony a7-IV
|____ 20240501-081423.jpg
|___ Motorola Razr70Ultra
|____ 20240506-102423.jpg
```

#### How to Enable the Folder Restructure feature

If you like the folder structure above, and you want to use this feature, you can do so with these simple steps:

1 - Add the following template to your Immich GUI: Administration -> Settings -> Storage Template -> Template:
```
{{y}}/{{album-startDate-y}}-{{album-startDate-MM}} - {{{album}}}/{{make}}_{{model}}/{{filename}}
```

2 - Enable the [Storage Template Migration job](#storage-template-migration-job-optional) feature

3 - Fill in every `USER_N_LABEL` in the `.env` file using one of the following options:
- Storage Label (Administration → Users → Edit → "Storage Label").
- UUID (Administration -> Users -> Profile -> ID).
- Use `admin` for the first created admin user that does not use Storage Label.

4 - Set the Folder Restructure variable to `true`:
```bash
FOLDER_RESTRUCTURE=true
```
  
Done. The Folder Restructure feature is now enabled. The safest way to test it for the first time is to use `./relocator.sh --dry-run --full`, which will run the Storage Template Migration job before telling you how many files would be relocated. If everything looks good to you, go ahead and run `./relocator.sh` with or without the `--limit N` flag.

> [!CAUTION]
> If you notice doubles during the next external library rescan, inspect the full path of each photo using the "i" icon via the Immich GUI. It is highly likely that the paths of the doubled items differ in casing between the two versions.
If your external library destination is mounted via CIFS/SMB (most NAS shares), the filesystem is case-insensitive. If a directory with different casing already exists at the destination (e.g. from a prior run or Immich's own indexing), the file may be placed in a directory with the wrong casing while the database records the intended case. This causes Immich to treat the file as new on the next scan, generating a duplicate. 
> `{{make}}` or `{{model}}` present in the Storage Template are the likely reason for failure here, inspect the casing and try using `{{model}}` only, instead of `{{make}}_{{model}}`, in your Storage Template to see if that prevents the issue in the future.


---
<br>
<div align="center">

## Pseudo `UserShared` - For the Immich Partner  (Optional)

</div>

> [!NOTE]
> This feature depends on:
> - Multi External Libraries are enabled (EXTERNAL_LIBRARIES_COUNT is bigger than 1)
> - Storage Template Migration job feature is enabled (you added a correct API key in the relevant block)
> - Every pic/video of the Immich library has been added to at least one album
> - For a neater result, enabling the Folder Restructure feature is also suggested

### Why this feature exists

Currently the Immich experience of users sharing media with their partner is somewhat limiting:
- A user can use "Partner Sharing", but that way **all** their pictures and videos are shared.
- A user can share just albums, but then the items contained in those albums are not shown in the partner's timeline.

So most people revert to using a third pseudo entity, which we will name `UserShared`. 
`UserShared` has "Partner Sharing" enabled with both partners, finally allowing the two actual users to see shared items in both albums **and** timeline view. 
**But there is a catch**: now both users need a second client on their devices to upload the picture/videos on the `UserShared` profile. And, also, there is a need to access that third account every time a tweak to an album/item is required. Still not as smooth as it could be.
  
Immich Relocator helps users to almost never having to interact with the `UserShared` profile, by relocating pictures from partners' personal accounts to the `UserShared` automatically. The script also changes the ownership of those files accordingly, so that it looks like they always belonged to `UserShared` to begin with. While, both partners can enjoy their more personal item/albums without needing to share everything with each other (no more all or nothing). And that is all without the need of a second Immich client on their devices.

### Use-case Example:
```
# IMMICH USERS: 
User1: Joe
User2: Andrea
User3: UserShared
EXT_LIBRARIES: /mnt/ext-lib-joe, /mnt/ext-lib-andrea, /mnt/ext-lib-usershared
```

Joe and Andrea go to visit Japan. Joe creates a new "Japan" album which shares with Andrea via Joe's own Immich profile. Andrea contributes by adding photos to the same album.
After the trip is over, the album "Japan" contains 200 pictures uploaded (owned) by Joe, and 250 owned by Andrea. Joe and Andrea cannot see each other's Japan photos in their timeline, only in album view.
After making sure the pics have been uploaded to the Immich server (and backed up), they delete the pictures from their own devices to free up some space.
Now one of them runs `./relocator.sh` with the Pseudo `UserShared` feature enabled, and in a few seconds:
- 450 pics are moved to an external library owned by `UserShared`.
- The same 450 pics are now owned by `UserShared`, not by Joe or Andrea anymore.
- If `UserShared` has Partner Sharing enabled with Joe and Andrea, they will both see the 450 pics in their timeline.
- The album "Japan" is still owned by Joe, still shared with Andrea, and still contains all the 450 pictures inside that both users can see in album view.

But it does not stop here. Joe and Andrea can still have their own private pictures in an entirely separate external library. These are the pictures they decided not to share; they will be relocated elsewhere and will **not** change ownership.

Most importantly, Joe and Andrea can still retrieve who took which photo in Japan, as their media will be safely stored in a subfolder named after their UUID or Storage Label.

### Folder Restructure Result After Relocation:
```
UserShared's External Library
|_ 2023-02 - Japan
|__ Joe
|___ Sony a7-IV
|____ 20230201-081423.jpg
|___ Motorola Razr70Ultra
|____ 20230206-102423.jpg
|__ Andrea
|___ Canon R6
|____ 20230201-112823.jpg
|___ iPhone 17
|____ 20230206-122423.jpg

Joe's External Library
|_ 2024-08 - Fishing
|__ Joe
|___ Sony a7-IV
|____ 20240801-081423.jpg
|___ Motorola Razr70Ultra
|____ 20240806-102423.jpg

Andrea's External Library
|_ 2025-11 - Trip w Mum
|__ Andrea
|___ Canon R6
|____ 20251101-112823.jpg
|___ iPhone 17
|____ 20251106-122423.jpg
```
*NOTE: The final result will look exactly like the example above **only** if the Immich Relocator's Folder Restructure feature and Immich Storage Label option are also enabled.*

### Logic:
Is the pic/video included in an album that is shared?
- IF **YES** (album is shared):
	- Relocate picture/video to `/mnt/ext-lib-usershared`
	- Change ownership of files to `UserShared` (so that now shared pics can be shown in timeline, via Partner Sharing)
	- Update database
- IF **NO** (album is unshared):
	- Relocate picture/video to User1/User2's External Libraries respectively
	- **Do not** change ownership
	- Update database


### How to Enable the Pseudo `UserShared` feature

1 - Make sure a "pseudo user" exists on your Immich server. You can name it `UserShared`, or however you like. This is a separate user that contains only items that both partners want to see in their timeline and album views. You do not need to add a Storage Label for this particular user, and it is not considered in the `EXTERNAL_LIBRARIES_COUNT`. 
Take note of `UserShared`'s UUID in the Immich GUI: Administration -> Users -> Profile -> ID, and add it to `OWNER_SHARED`, replacing the dummy `00000000-0000-0000-0000-000000000000` value in the `.env` file.
  
2 - Make sure `UserShared` has its own dedicated external library, and that `UserShared` actually owns it. Add the external library name to `LIBRARY_NAME_SHARED` exactly as it is shown on the Immich GUI.
  
3 - Add the actual path (e.g. `/mnt/ext-lib-usershared`) to `DEST_SHARED` in the `.env` file.

4 - Enable the [Storage Template Migration job](#storage-template-migration-job-optional) feature
  
Done. The Pseudo `UserShared` feature is now enabled.

> [!WARNING]
> - The script **only checks if the pic/video is contained in an album**, and if that album is shared. If **yes**, it relocates it to the shared external library; if **no**, it relocates it to the personal library. It does not check if it is shared with Andrea or Joe. So, **if you share albums with multiple users, this feature may not suit you**.
> - If items do not belong to, at least, one album, then the whole logic becomes far more fragile and unpredictable. Find items that are not in any album via the Immich GUI: Search Option -> Display options -> "Not in any album" to visualise any media not in an album and add them to a shared or unshared album.
> - If you use this feature then make sure to delete any picture/video from your devices before running the `relocator.sh` script. Immich's deduplication only works for files owned by the same user. But since ownership is changed, if you don't **delete the files from partners' devices first you'll end up with as many duplicates as there are shared files**.
> - **Stack ownership inconsistency**. Immich Relocator only changes the ownership of an individual asset. When an asset that is part of a stack gets its ownership changed to UserShared, the stack record itself remains owned by the original user. This means the primary asset is now owned by UserShared while the stack container still belongs to the original owner, creating an inconsistent state. This may cause unexpected behavior when viewing or managing stacked photos. For stacked assets being relocated with ownership change, the script will warn you but will not skip them. If you want to avoid this issue, either unstack these photos before running the script, or avoid using the Pseudo UserShared feature entirely on libraries containing stacks.
> - Immich Relocator only changes the ownership of an item, so things like **faces and stacks stay with the original owner**. UserShared will not see these faces in their People section and Immich does not automatically regenerate faces for the new owner.


## Reverse Relocation (`--reverse`, Optional)

Run `./relocator.sh --reverse` to move assets from your configured External Libraries back into Immich's internal `library/` folder and update the database (`originalPath`, `isExternal = FALSE`, `libraryId = NULL`). `ownerId` and `checksum` are preserved.

### Flags

| Flag | Description |
|------|-------------|
| `--reverse` | Enable reverse relocation (passed to `relocator.sh`) |
| `--dry-run` | Count-only: prints total files to relocate, no side effects |
| `--full` | With `--dry-run`: prints per-file planned moves |
| `--library NAME` | Reverse only the named configured external library |
| `--limit N` | Process only the first N assets |
| `--verbose` | Log every processed file |

### Destination layout

- The path relative to the external library root is preserved under `library/` (for example `<dest>/alice/2026/a.jpg` becomes `library/alice/2026/a.jpg`).
- No label or `ownerId` component is added. This matches the default forward layout for assets from `library/` and avoids duplicated path components on a forward/reverse round trip.

### Caveats

- `ownerId` is preserved. For the shared library, `ownerId` stays as `UserShared`.
- Assets originally under `upload/` return to `library/`; the external path does not record which top-level folder they came from.
- If `FOLDER_RESTRUCTURE=true`, reverse moves files and updates the database but does not recreate the previous internal folder tree; external relative paths are preserved.
- After reversing, pause or remove the external library scan in Immich so files are not re-imported as external assets.
- Always run `--dry-run` first and back up your database before a full run.
- No files or directories are ever deleted from the external libraries.

---
<br>
<div align="center">

## Troubleshooting

</div>


| Symptom                                                  | Fix                                                                                                                                                                  |
| -------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ERROR: another instance is running (PID …)`             | A previous run is still active. Wait, or force-remove: `rm ~/immich-relocator/.lock`                                                                                 |
| `ERROR: immich-server is not running`                    | Your Immich stack crashed or was stopped. Start it: `cd $COMPOSE_DIR && docker compose up -d`                                                                        |
| `ERROR: Failed to query database`                        | Check `PGUSER`, `PGPASSWORD`, `POSTGRES_CONTAINER` in `.env`. Verify the Postgres container is up: `docker ps \| grep immich_postgres`                                |
| `ERROR: Library 'X' not found`                           | The library name in `.env` doesn't match the one in the Immich GUI exactly (case-sensitive).                                                                         |
| `WARN: RENAME_SED does not match current storage labels` | Your `USER_N_LABEL` values don't match what's in the file paths. Check that the storage labels in the GUI match your `.env`.                                         |
| `Skipped (no label match): N`                            | Some files don't have a recognised storage label in their path. Check the verbose log to see which ones.                                                             |
| Backup file appears "truncated"                          | The backup is likely fine — the integrity check searches for the `PostgreSQL database dump complete` marker. If it's missing, the `pg_dump` was interrupted. Re-run. |

---
<br>
<div align="center">

## Unattended / Cron usage

</div>


You can schedule Immich Relocator via cron, but be aware:

- If using the Pseudo `UserShared` feature, you should ensure that users have deleted the media from their own devices before the cron fires (see the warning in the Pseudo `UserShared` section).
- The lock file prevents overlapping runs. If a previous run is still going, the new one exits immediately.
- Also remember that the Storage Template Migration job (if enabled) can take a long time for very large libraries. If you keep using Immich Relocator regularly, this process will become much faster, but it still depends on how many pictures/videos you usually upload to the server.

Example cron (runs daily at 03:00):
```
0 3 * * * /home/youruser/immich-relocator/relocator.sh >> /home/youruser/immich-relocator/cron.log 2>&1
```


---

<br>
<div align="center">

## A.I. Disclosure & Disclaimer

</div>


Although a lot of manual hard work went into this project, a large part of the Immich Relocator code was implemented by various AI models. Having said that, multiple developers, with actual blood in their veins, have envisioned the logic and tested the outcomes as thoroughly as possible in their testing environments. 
Every word contained in this readme file (apart from the prerequisites and troubleshooting tables) was written by a human hand, to ensure the usage is clear and with detailed examples.
Please use Immich Relocator cautiously, especially during your first runs, and even more so after any Immich update.

