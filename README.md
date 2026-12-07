# dab-builder

Interactive tool that turns **existing** Databricks jobs and Genie spaces into a Declarative Automation Bundle,
with prod settings, ready to push to your repo (Azure DevOps, GitHub, ...). Runs locally against any workspace login.

    ./dab-builder.sh            # interactive (arrow keys / space / enter)

Needs: Databricks CLI, python3 + PyYAML (`python3 -m pip install --user pyyaml`), git (optional).

What it does
1. Pick the dev workspace profile (or log in to a new one).
2. New bundle / update an existing bundle (items already in it are pre-selected; new ones can be added) /
   sync an existing bundle from dev (refresh everything already in it, no questions, prod settings untouched).
   The bundle folder can be local (your git clone) **or a workspace path** (`/Workspace/.../<git folder>/<bundle>`):
   the Git folder is downloaded to a local working copy, the bundle reuses notebooks next to it (`../src` via `sync.paths`),
   and the bundle files are uploaded back at the end - then Commit & Push from the Git folder.
3. Pick jobs and Genie spaces (checkbox pickers).
4. Generates the bundle files, downloads the notebooks the jobs use (plus notebooks/modules in the same folders) into `src/`, makes every notebook path relative.
5. Turns chosen job parameters into `${var.x}` variables (dev values in databricks.yml).
6. Genie: warehouse (and optionally catalogs) become variables so the same space deploys to prod.
7. Prod wizard -> `targets/prod.yml`: host (login checked), run-as service principal, tags, variable values (defaults = current prod values),
   per-job schedule (cron, always UTC), failure emails (list, validated), timeout (5 min - 48 h guardrails; DAB_TIMEOUT_MIN/MAX),
   serverless performance target or job-cluster node type / workers.
8. Links NEW items to the existing dev jobs/Genie spaces (already-linked ones are reported, not re-linked), validates dev + prod.
9. Uploads the bundle back to the workspace Git folder (workspace mode) or commits/pushes your local clone.
   How prod is deployed (CI/CD pipeline, approvals) is left to your developers: `databricks bundle deploy -t prod`.

Scripted use: `--profile P --mode new|existing|sync --bundle-dir D --bundle-name N --jobs id,id --genie id,id --prod-profile P --no-bind --no-upload --yes`
