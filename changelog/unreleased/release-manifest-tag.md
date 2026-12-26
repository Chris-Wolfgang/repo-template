type: fix

`BUILD-MANIFEST.txt` records the release tag again. Since releases moved to a tag push, its `tag:` line was blank. The `trigger-docs` sample printed by `Setup-GitHubPages.ps1` had the same mistake and now uses `github.ref_name`.
