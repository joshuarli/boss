# boss

Read the [roadmap](docs/roadmap.md) first. Resume open work from `work/tickets/` and its linked `work/decisions/`; the roadmap retains design and acceptance criteria. Before parking work or reporting an owner blocker, cite its canonical decision ID in the affected ticket and handoff. A record grants no permission to act or answer for the owner.

- This repository is public and generic. No host, person, project, address or token of an owner goes in it.
- Ship XSH, plus plain HTML, CSS and JavaScript for the page. No build step, package manager or framework.
- Use the pinned pair from `dev/acquire`. Run check, lint and test before each commit.
- Never edit a released entry of `STEPS` in `boss/store.xsh`; add a new one.
- A message is acknowledged only after it is committed, and whatever still needs doing is read from the store.
- The model never gets a shell. It acts only through the tools in `tools.xsh`, which record what to do; the service does it.
- An effect that must not happen twice is an xd effect with a policy and, for `Once`, a way to find out whether it happened.
- `boss/work.xsh` stores checkpoints. A change that an older one cannot be read as needs a new version of the kind.
