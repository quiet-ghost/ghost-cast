# Release guide

For maintainers. Users should start with the [main README](../README.md).

Publishing has never run against a real GitHub repository. Treat the first run of each channel as a test.

## Channels and versions

The version alone decides the channel. Nothing at runtime can change it.

| Channel | Version | Command and directory name |
| --- | --- | --- |
| stable | `X.Y.Z`, no leading zeros, not `0.0.0` | `ghost-cast` |
| dev | `0.0.0-dev.N`, N of 1 or more | `ghost-cast-dev` |
| local | `0.0.0-local`, a plain source build | `ghost-cast-local` |

Each number has at most 9 digits. Anything else is refused. The only target is `linux-x86_64`.

`scripts/version.sh` produces and checks versions:

```sh
scripts/version.sh dev              # 0.0.0-dev.N, N = first-parent commit count
scripts/version.sh stable 0.1.0     # validates and prints the version
scripts/version.sh channel 0.1.0    # prints stable or dev
```

Because N counts commits, don't rewrite the history of the default branch. A lower count is a lower version.

## Feeds and keys

A feed is a flat https folder, one per channel, with no trailing slash. It holds the manifest (`<app>-linux-x86_64.json`), its signature (`.minisig`) and the archive.

Each channel has a minisign key pair and, optionally, a spare. The public keys and the feed URL are compiled into the program. No setting, environment variable or flag changes them. The signature is what's trusted; TLS is only transport. Updates use `curl` and `minisign`, never Blood's own crypto or TLS, which are unaudited.

[`channels.json`](channels.json) is the only switch. A channel with an empty feed and no keys builds with updates off, and publishing refuses.

## What an update checks

Any failure stops the update and leaves the installed versions as they were.

1. A feed and keys are compiled in, and the program is running from its installed version folder.
2. No other update holds the lock. The staging folder is emptied.
3. The manifest (at most 64 KiB) and signature (at most 4 KiB) are downloaded. A compiled-in key must verify the manifest before it is parsed.
4. The manifest must be schema 1, with this build's app, channel and target, a version of that channel, the exact expected archive name, a size from 1 byte to 1 GiB and a 64-character lower-case SHA-256.
5. The version is compared with the higher of the running and pending versions. Equal means nothing to do. Lower is refused as a downgrade. A rejected version is skipped.
6. The archive is downloaded and must match the size and SHA-256. It is unpacked into staging, and the program's `--version` must print the expected identity. It is flushed to disk, moved into place and only then marked pending.

`update check` stops after step 5.

The launcher switches to a pending version at the next normal start, never while the app is running. A new version gets two starts to confirm itself. On the third, the launcher goes back to the previous version and rejects the new one. An unconfirmed version is settled this way before a newer pending one is tried.

## Turn a channel on

Do this once per channel.

1. **Decide hosting.** Clients must be able to read the feed without signing in. `scripts/publish.sh` publishes only to GitHub Releases:
   - stable: `https://github.com/<owner>/<repo>/releases/latest/download`
   - dev: `https://github.com/<owner>/<repo>/releases/download/dev`

   Another static host works for clients, but you'd have to upload the files yourself.
2. **Make a key pair and a spare, offline.** Keep them outside the checkout. Use a different pair for each channel.

   ```sh
   minisign -G -p ghost-cast-dev.pub -s ghost-cast-dev.key
   minisign -G -p ghost-cast-dev-spare.pub -s ghost-cast-dev-spare.key
   ```

   Back up both secret keys and their passwords. The spare's secret key stays offline.
3. **Add the public values** to `release/channels.json` in a reviewed change. A key is the line starting with `RW` in the `.pub` file.

   ```json
   "dev": { "feed": "https://github.com/<owner>/<repo>/releases/download/dev", "keys": ["RW...", "RW..."] }
   ```

4. **Add the secrets.** Create the GitHub environment `dev` or `stable` and limit it to the default branch. Require reviewers on `stable`. Store the whole secret key file and its password there:

   | Environment | Secret key | Password |
   | --- | --- | --- |
   | `dev` | `DEV_MINISIGN_SECRET_KEY` | `DEV_MINISIGN_PASSWORD` |
   | `stable` | `STABLE_MINISIGN_SECRET_KEY` | `STABLE_MINISIGN_PASSWORD` |

5. **Run the workflow** from the default branch: **Dev build** or **Stable release**.

Installs built before this have no feed and never update. Install the first published build by hand, with the archive, manifest and signature from the feed:

```sh
packaging/linux/install.sh --package ARCHIVE --manifest MANIFEST --key PUBKEY
```

## Cut a build

Publish only from the default branch, through the workflows.

**Dev.** Once the channel is on, every push to `master` runs the **Dev build** workflow. You can also run it by hand. It publishes to a rolling pre-release tagged `dev`, never marked latest. It refuses to go backwards from the published manifest and keeps the 5 newest archives.

**Stable.** Choose a new `X.Y.Z`, run the **Stable release** workflow with it and approve the run. It must be higher than the latest release, and the tag `vX.Y.Z` must not exist. The release is drafted with all files, then published as latest.

To check a build before publishing, preview the `gh` commands without changing anything:

```sh
scripts/publish.sh --dir DIR --dry-run
```

`DIR` must hold the archive, manifest and signature, made with `scripts/package.sh` and `scripts/sign.sh`.

## Roll back or withdraw a bad build

**Ship a higher version.** Clients never go backwards from the feed, so republishing or restoring an older build doesn't move anyone back.

- Dev: revert the change on the default branch and publish. The revert raises N.
- Stable: fix or revert, then release a higher `X.Y.Z`.

Removing a bad build from the feed doesn't remove it from machines that already downloaded it.

On a single machine:

- A version that fails to confirm is rolled back automatically.
- A version that starts but misbehaves can be rejected with `ghost-cast rollback` (or `ghost-cast-dev rollback`). The previous version returns at the next start.

## Rotate or replace a key

A build lists at most two public keys. `scripts/sign.sh` accepts a signature only if it matches a key in `channels.json`, so the signing key must be trusted by both the new build and the installed ones.

Say installs trust key A and spare B, and A must go (rotation or loss):

1. Make a new pair C, offline.
2. Change the channel's keys in `channels.json` from A, B to B, C.
3. Replace the environment secrets with B's secret key and password.
4. Publish a higher version. It is signed with B, which installs already trust.

Keep signing with B for as long as you can. A machine that hasn't updated since the change still trusts only A and B.

- **Both keys lost:** installed copies can't be updated. Users must reinstall a build with new keys.
- **A key leaked:** remove it as above, without delay. Installs that haven't updated still trust it, and anyone who also controls what the feed serves could give them a build. Tell users, and check who can write to the feed.

## Known limits

- No expiry on manifests. An old signed manifest can be replayed to hold a machine on its version.
- The launcher itself changes only when the installer is run again. An update doesn't replace it.
- Updates are checked at a normal start, not during a long session.
- Linux x86-64 only.
- Publishing has never run against a real GitHub repository.
