# Contributing

This project welcomes contributions and suggestions.  Most contributions require you to agree to a
Contributor License Agreement (CLA) declaring that you have the right to, and actually do, grant us
the rights to use your contribution. For details, visit https://cla.opensource.microsoft.com.

When you submit a pull request, a CLA bot will automatically determine whether you need to provide
a CLA and decorate the PR appropriately (e.g., status check, comment). Simply follow the instructions
provided by the bot. You will only need to do this once across all repos using our CLA.

This project has adopted the [Microsoft Open Source Code of Conduct](https://opensource.microsoft.com/codeofconduct/).
For more information see the [Code of Conduct FAQ](https://opensource.microsoft.com/codeofconduct/faq/) or
contact [opencode@microsoft.com](mailto:opencode@microsoft.com) with any additional questions or comments.

## How to contribute

1. **Open an issue first** for anything non-trivial so we can discuss scope before you invest time.
2. **Fork** this repo and create a feature branch off `main`.
3. Run the local validator before you push:
   ```bash
   pwsh -Command "Invoke-Pester -Path tests/"
   bicep build bicep/main.bicep
   python3 working/validate.py        # repo-specific static checks
   ```
4. Open a PR against `main`. CI must be green and one reviewer must approve.
5. Keep changes small and focused — one logical change per PR.

## What we look for

- **Parity with the reference architecture** — changes that improve safety, cost accuracy, or the signal-to-noise of alerts are especially welcome.
- **No secrets** — placeholders only. CI blocks PRs that introduce GUIDs, webhooks, or tenant identifiers.
- **Documentation updates** alongside code changes — the README, `IMPLEMENTATION.md`, and the Power BI spec must stay in sync with the runbooks.

## What we won't merge

- Changes that require a specific tenant/subscription to work.
- Breaking changes to the tag schema (`FabricAutoScale`, `FabricMaxSku`, etc.) without a migration note.
- New runtime dependencies beyond the modules already listed in `bicep/main.bicep`.
