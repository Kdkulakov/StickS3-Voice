# Contributing

Read the [build guide](docs/build.md). Use synthetic fixtures and disposable credentials. Keep private settings, local addresses and backups outside Git.

Before submitting a pull request, run the relevant test scripts, `python3 scripts/check-public.py` and `gitleaks dir --redact .` on a clean checkout. Include the platforms tested, steps to reproduce, and any USB protocol or storage compatibility changes. Check both English and Russian Mac labels.

Do not publish builds containing secrets. Review [third-party notices](THIRD_PARTY.md) before redistribution.
