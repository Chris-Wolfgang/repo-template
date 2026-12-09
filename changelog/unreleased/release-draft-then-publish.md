type: feature

`release.yaml` now runs on a `v*` tag push and publishes the release itself: it attaches every asset to a draft release (reusing a draft saved in the UI, or creating one), then publishes it, so releases can be made immutable (**Settings → General → Releases → Enable release immutability**). A release published directly from the UI is refused before anything is built or pushed to NuGet. `RELEASE-WORKFLOW-SETUP.md`, `DOCFX-VERSION-PICKER.md` and `REPO-INSTRUCTIONS.md` describe the tag-push flow (design: repo-template#340, workflow: repo-template#742).
