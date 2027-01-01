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

[`channels.json`](channels.json) is the only switch. A channel with an empty feed and no keys builds with updates off, and publishing refuses. `scripts/channels.sh check` runs in CI and refuses a wrong feed, a malformed key or a key used twice.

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

## Turn the dev channel on

Do this once. Merging step 4 publishes the first build, so the order matters.

1. **Make a key pair and a spare** on a trusted machine while it's offline. Use a separate terminal and close it after this step. `minisign` asks for a password without showing it. Use a different one for each key.

   ```sh
   umask 077
   mkdir ~/ghost-cast-keys && cd ~/ghost-cast-keys
   minisign -G -p dev.pub -s dev.key
   minisign -G -p dev-spare.pub -s dev-spare.key
   ```

   Check that each secret key, its password and its public key belong together:

   ```sh
   echo test >test.txt
   for name in dev dev-spare; do
       minisign -S -s "$name.key" -m test.txt && minisign -V -p "$name.pub" -m test.txt
   done
   ```

   Back up both `.key` files to offline storage, and keep the passwords somewhere else, such as a password manager. Check that the backup opens. Then, before you go online again, delete the working copy of the spare:

   ```sh
   rm dev-spare.key
   ```

2. **Create the `dev` environment** and limit it to `master`:

   ```sh
   repo=quiet-ghost/ghost-cast
   gh api -X PUT "repos/$repo/environments/dev" --input - <<'JSON'
   {"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
   JSON
   gh api -X POST "repos/$repo/environments/dev/deployment-branch-policies" -f name=master -f type=branch
   ```

   If it doesn't exist, the first run creates it without the branch limit. Leave immutable releases off in the repository settings. The dev release replaces its files.

3. **Store the secrets** in that environment. The second command asks for the password and hides it:

   ```sh
   gh secret set DEV_MINISIGN_SECRET_KEY --repo "$repo" --env dev <~/ghost-cast-keys/dev.key
   gh secret set DEV_MINISIGN_PASSWORD --repo "$repo" --env dev
   gh secret list --repo "$repo" --env dev
   ```

   Then delete the working copy of `dev.key`. The offline backup stays.

4. **Add the public keys** in a pull request, and update the install section of the [README](../README.md) to say the dev feed is live. The script sets the feed, and refuses secret keys and anything that isn't a public key. From the root of your checkout:

   ```sh
   scripts/channels.sh set-dev ~/ghost-cast-keys/dev.pub ~/ghost-cast-keys/dev-spare.pub
   ```

   Compare both `RW...` lines with your `.pub` files before you approve. **Merging publishes the first build.**

5. **Check the result.** When the **Dev build** run is green, update your checkout and install from the feed:

   ```sh
   scripts/install-dev.sh
   ghost-cast-dev --version
   ```

   After the next merge has published, run `ghost-cast-dev update`, then start it again. It should report the higher version.

If a secret is missing or wrong, the run fails before it publishes anything. Fix the secret and rerun it.

`scripts/install-dev.sh` downloads the manifest, signature and archive, and trusts only the keys in the checkout. Use it for the first install and to replace a build that has no feed: those never update.

## Turn stable on

Stable has never been set up. It works the same way, with its own keys, a `stable` environment that requires reviewers, and the secrets `STABLE_MINISIGN_SECRET_KEY` and `STABLE_MINISIGN_PASSWORD`. Its feed is `https://github.com/quiet-ghost/ghost-cast/releases/latest/download`. Add the feed and keys to `channels.json` by hand, then run `scripts/channels.sh check`. Releases start only from the **Stable release** workflow.

## Cut a build

Publish only from the default branch, through the workflows.

**Dev.** Once the channel is on, every push to `master` runs the **Dev build** workflow. You can also run it by hand. It publishes to a rolling pre-release tagged `dev`, never marked latest. It refuses to go backwards from the published manifest and keeps the 5 newest archives. The `dev` tag stays on the first published commit; the release notes name the current one. If an upload fails partway, clients refuse the update until you rerun the workflow.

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

1. Make a new pair C, offline. Back it up and delete its working secret key, as in step 1 above.
2. Replace the environment secrets with B's secret key and password. Until step 3 is merged, runs still sign with a key that installs trust.
3. Change the keys from A, B to B, C in a pull request. For dev: `scripts/channels.sh set-dev B.pub C.pub`. It refuses a main key that installs don't trust.
4. Merging publishes a higher dev version. For stable, release one. It is signed with B, which installs already trust.

Keep signing with B for as long as you can. A machine that hasn't updated since the change still trusts only A and B.

- **Both keys lost:** installed copies can't be updated. Users must reinstall a build with new keys. `set-dev` refuses this on purpose, so replace both keys in `channels.json` by hand and run `scripts/channels.sh check`. Replace the secrets before you merge.
- **A key leaked:** remove it as above, without delay. Installs that haven't updated still trust it, and anyone who also controls what the feed serves could give them a build. Tell users, and check who can write to the feed.

## Known limits

- No expiry on manifests. An old signed manifest can be replayed to hold a machine on its version.
- The launcher itself changes only when the installer is run again. An update doesn't replace it.
- Updates are checked at a normal start, not during a long session.
- Linux x86-64 only.
- Publishing has never run against a real GitHub repository.
