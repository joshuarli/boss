# boss

A permanent Chief of Staff in one text chat. Boss runs on one always-on host, and you talk to it from a phone over a
private network. The conversation outlives the browser, the process and the host's reboots.

Today it answers questions about what your status commands report. It cannot act yet: running workers, approvals and
notifications are the next stages of the [roadmap](docs/roadmap.md).

## Run it

```sh
export PATH="$(dev/acquire):$PATH"
cp boss.example.toml ~/.config/boss/boss.toml    # then change every value, and write orders.md beside it
xsh main.xsh -- serve ~/.config/boss/boss.toml
xsh main.xsh -- pair ~/.config/boss/boss.toml    # prints the page address and a code for the page
```

`dev/acquire` downloads the XSH release that [sources.lock.json](sources.lock.json) pins and checks its digest. Boss
listens on loopback only. Put an HTTPS proxy in front of it that keeps the `Host` header, on a network only you can
reach. The page needs HTTPS, because browsers store the pairing cookie only then. To try it on
the host itself, `origin = "http://localhost:PORT"` works too.

To install a commit on a host, `dev/tree DIRECTORY` collects its files with the pinned `xsh` for that platform. Run
`DIRECTORY/xsh DIRECTORY/main.xsh -- serve SETTINGS` under the host's service manager.

| Command | Does |
| --- | --- |
| `serve SETTINGS` | Serves the chat and answers messages until it is stopped |
| `pair SETTINGS` | Prints the page address and a code that pairs one device, once, within ten minutes |
| `unpair SETTINGS` | Forgets every device, for example after losing a phone |

## Know before you use it

- **Privacy.** The model provider sees your standing orders, the recent chat and the output of every fact command.
- **Your settings file is not a place for secrets.** It is made to live in public dotfiles. The chat and the paired
  devices are in the state directory, readable by your user alone.
- **Backup.** Copy the chat with `sqlite3 STATE/boss.sqlite ".backup FILE"`, not by copying the file while Boss runs.
- **A program that runs as your user can read the chat and pair itself.** Pairing keeps out the rest of the network.

## Develop

```sh
xsh dev/check-runtime.xsh
xsht check .
xsht lint .
xsht test
```

The tests start the real service with a scripted model and kill it at awkward moments.

Licensed under [Apache-2.0](LICENSE).
