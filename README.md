# serenityapps/workflows

Reusable GitHub Actions workflows shared by every serenityapps app and the `kit` repo.
Apps call them by commit SHA, never by branch or tag.

| Workflow | What it does |
| --- | --- |
| `build-android.yml` | Builds release APKs (one per ABI) and uploads them as a run artifact. With `sign: throwaway` the APKs are signed with a key generated in the job and thrown away after it. |
| `test-release.yml` | Puts the APKs from `build-android.yml` on the caller's `test-build` pre-release, with their SHA-256 in the notes. For testing only; never a store build. |

Plans and the full list of workflows to come: `serenityapps/roadmap`, `specs/PLATFORM.md` §4.

Apache-2.0.
