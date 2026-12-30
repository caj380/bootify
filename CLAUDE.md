# Bootify: notes for Claude Code

Read `CONTRIBUTING.md` first. It covers the layout, build, VM testing and the
known pitfalls (XP local-source setup, initramfs quirks, CRLF for Windows files).

Rules for working in this repo:

- Never write personal data into the repo, commits, issues or PRs: no real
  passwords, product keys, usernames, hostnames, e-mail addresses or local file
  paths. `bootify.conf` is git-ignored for this reason. Use placeholders.
- Never commit ISOs, disk images or build output.
- Run the syntax check from CONTRIBUTING.md before proposing a change. Run it in
  the Alpine container, because the host may be macOS bash 3.2.
- Boot-test in QEMU when you change the install flow. Report exactly which steps
  were exercised and which were not.
- VM test disks go on a local disk, never on a network share.
- Work on a branch and open a PR; don't push to `main` directly.
