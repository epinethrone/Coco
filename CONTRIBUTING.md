# Contributing

## Checks

```sh
python3 -m venv .venv && .venv/bin/pip install jsonschema==4.26.0 cryptography==46.0.3
.venv/bin/python scripts/run_checks.py
```

That runs the privacy check, the source rules and every Python suite. The contract suite needs
OpenSSL 3 (`brew install openssl@3`). App tests run in Xcode, or with
`python3 scripts/verify_hermes.py --destination 'platform=iOS Simulator,id=<UDID>' --self-test`.
Use a simulator without private chats in it.

## Privacy check

Turn on the local hook once, so a commit with personal data is refused:

```sh
git config core.hooksPath .githooks
```

It looks for patterns such as keys, tokens, home folder paths, private network names, device and
team identifiers, and e-mail addresses. CI checks reachable Git history. This does not inspect binary
media or prove that a repository is safe to publish. Put
words only you should know about (your name, street, server names) in `.private/privacy-terms.txt`,
one per line. Git ignores that file, and matches are reported without printing the word.

Use invented people, places and addresses in tests.

## Rules for changes

- [AGENTS.md](AGENTS.md) holds the design and engineering rules; they apply to people too.
- A new country, outlet or language for Feed is a row in `personalization/regions.py` and
  `host/personalization/channel_registry.py`, never a default for everyone.
