type: fix

`Setup-BranchRuleset.ps1` now uses the repository passed with `-Repository`, or its own default, in a repository generated from the template. Before, it ignored both and fell back to `gh repo view`. When `gh repo view` finds no repository, which happens outside a git checkout, all four `Setup-*.ps1` scripts now stop with an error. Before, they went on with a blank name and failed with `/repos//rulesets: 404 Not Found`.
