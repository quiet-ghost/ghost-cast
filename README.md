<div align="center">

<img src=".github/assets/logo.png" alt="Ghost Cast" width="156">

# Ghost Cast

**An open source streaming and recording studio, written in [Blood](https://github.com/anomalyco/blood).**

[Run locally](#run-locally) · [Release guide](release/README.md) · [Contributing](CONTRIBUTING.md) · [MIT License](LICENSE)

</div>

> [!NOTE]
> **Pre-alpha.** The current build runs in the terminal and lets you test installation, signed updates, and rollback. There’s no editor, capture, recording, or streaming yet.

## Run locally

On Linux x86-64-v3, install the [Blood](https://github.com/anomalyco/blood/releases) version pinned in [`package.blood`](package.blood) and Clang 16 or newer. From the project root:

```sh
blood run
```

This prints the build version and update status without installing Ghost Cast.

<details>
<summary>Install a local build</summary>

You’ll also need `jq`, `minisign`, `curl`, and `flock`. Make sure `~/.local/bin` is on your `PATH`.

Use `--unsigned` **only for packages you build yourself**. It skips signature verification.

```sh
scripts/package.sh --version 0.0.0-dev.1 --out dist
packaging/linux/install.sh --package dist/ghost-cast-dev-0.0.0-dev.1-linux-x86_64.tar.gz --unsigned
ghost-cast-dev
```

You can install the stable build alongside dev. Each keeps its own settings and data.

```sh
scripts/package.sh --version 0.0.1 --out dist
packaging/linux/install.sh --package dist/ghost-cast-0.0.1-linux-x86_64.tar.gz --unsigned
ghost-cast
```

There’s no public update feed yet. See the [release guide](release/README.md) for how signing and updates work.

To uninstall either build, run the corresponding command. Your settings and data stay in place.

```sh
packaging/linux/install.sh --uninstall ghost-cast-dev
packaging/linux/install.sh --uninstall ghost-cast
```

</details>

<details>
<summary>Run the test suite</summary>

```sh
scripts/check.sh
```

This runs the Blood checks and tests, then exercises both installers and the updater with temporary signing keys.

</details>

## How does this relate to OBS?

Ghost Cast is an independent implementation, not an OBS fork or a frontend for `libobs`. We’re targeting compatibility with OBS scene collections and the [obs-websocket v5 protocol](https://github.com/obsproject/obs-websocket/blob/master/docs/generated/protocol.md) so tools like Streamer.bot can keep controlling your show.

Ghost Cast is not affiliated with the OBS Project.

## License

The code is [MIT](LICENSE) © quietghost. The Ghost Cast logo and app icon [aren’t covered by that license](LICENSE).
