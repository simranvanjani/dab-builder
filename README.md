# dab-builder

Interactive tool that turns **existing** Databricks jobs and Genie spaces into a Declarative Automation Bundle,
with prod settings and an Azure DevOps pipeline. Runs locally against any workspace login.

    ./dab-builder.sh            # interactive (arrow keys / space / enter)

Needs: Databricks CLI, python3 + PyYAML (`python3 -m pip install --user pyyaml`), git (optional).

What it does
1. Pick the dev workspace profile (or log in to a new one).
2. New bundle / add to an existing bundle / refresh Genie spaces after editing them in dev.
   The bundle folder can be local (your git clone) **or a workspace path** (`/Workspace/.../<git folder>/<bundle>`):
   the Git folder is downloaded to a local working copy, the bundle reuses notebooks next to it (`../src` via `sync.paths`),
   and the bundle files are uploaded back at the end - then Commit & Push from the Git folder.
3. Pick jobs and Genie spaces (checkbox pickers).
4. Generates the bundle files, downloads the notebooks the jobs use (plus notebooks/modules in the same folders) into `src/`, makes every notebook path relative.
5. Turns chosen job parameters into `${var.x}` variables (dev values in databricks.yml).
6. Genie: warehouse (and optionally catalogs) become variables so the same space deploys to prod.
7. Prod wizard -> `targets/prod.yml`: host, run-as service principal, tags, variable values, per-job schedule (cron/timezone), failure email, timeout, serverless performance target or job-cluster node type / workers.
8. Optionally links the bundle to the existing dev jobs/Genie spaces (dev deploys update them in place), validates dev + prod.
9. Optionally writes `azure-pipelines.yml` (PR: validate; merge: approval -> deploy prod) and commits/pushes.

Scripted use: `--profile P --mode new|existing|refresh-genie --bundle-dir D --bundle-name N --jobs id,id --genie id,id --prod-profile P --no-bind --no-upload --yes`
