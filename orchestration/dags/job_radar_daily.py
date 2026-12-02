"""Local orchestration of the Vietnam Data/AI Job Radar warehouse.

Scraping runs in the cloud (GitHub Actions writes raw files to the private data repo).
This DAG keeps the LOCAL warehouse, Metabase and site preview in sync with it:

    sync_raw_data -> has_new_data -> load_topdev ----\
                                     load_careerlink --> dbt_build -> build_site_preview
                                                                   -> refresh_metabase

* Runs every 3 hours because GitHub's schedule often starts hours late; when the data
  repo has no new commit the run short-circuits and nothing is rebuilt (manual runs
  always rebuild).
* Every step is idempotent (loads replace whole day partitions, dbt rebuilds models),
  so retries and re-runs are safe.
* dbt_build is the quality gate: if any data test fails, the site preview and Metabase
  are not refreshed with bad data.
"""

import os
import shutil
import subprocess
from datetime import datetime, timedelta

from airflow.sdk import dag, get_current_context, task

RADAR_HOME = os.environ.get("RADAR_HOME", "/opt/radar")
VENV = "/home/airflow/radar-venv/bin"
DATA_DIR = f"{RADAR_HOME}/data"
DATA_REPO_SSH = os.environ.get("DATA_REPO_SSH", "git@github.com:tampth-de/vn-data-job-radar-data.git")
KEY_MOUNT = "/run/secrets/data_repo_key"

# git refuses repos owned by another user (the bind mount); trust this one explicitly
GIT_ENV = {
    "GIT_CONFIG_COUNT": "1",
    "GIT_CONFIG_KEY_0": "safe.directory",
    "GIT_CONFIG_VALUE_0": "*",
}


def _git(*args: str, env: dict | None = None) -> str:
    result = subprocess.run(["git", "-C", DATA_DIR, *args], capture_output=True, text=True,
                            env={**os.environ, **GIT_ENV, **(env or {})})
    if result.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout.strip()


default_args = {
    "owner": "radar",
    "retries": 2,
    "retry_delay": timedelta(minutes=5),
}


@dag(
    dag_id="job_radar_daily",
    description="Pull raw data, load the warehouse, run dbt with data tests, refresh dashboards",
    schedule="15 */3 * * *",
    start_date=datetime(2026, 12, 1),
    catchup=False,
    max_active_runs=1,
    default_args=default_args,
    tags=["radar", "dbt", "warehouse"],
    doc_md=__doc__,
)
def job_radar_daily():

    @task
    def sync_raw_data() -> dict:
        """Fast-forward data/ to the private data repo using a READ-ONLY deploy key."""
        if not os.path.exists(KEY_MOUNT):
            raise FileNotFoundError(f"read-only deploy key not mounted at {KEY_MOUNT} (see README)")
        # bind-mounted files are world-readable; ssh insists on a private copy
        key = "/tmp/data_repo_key"
        shutil.copyfile(KEY_MOUNT, key)
        os.chmod(key, 0o600)
        ssh = {"GIT_SSH_COMMAND": f"ssh -i {key} -o IdentitiesOnly=yes "
                                  "-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/tmp/known_hosts"}

        before = _git("rev-parse", "HEAD")
        if _git("status", "--porcelain"):
            # data/ mirrors the repo; set local edits aside instead of failing (recoverable)
            _git("stash", "push", "--include-untracked", "-m", f"airflow auto-stash {datetime.now():%Y-%m-%d %H:%M}")
        _git("pull", "--ff-only", DATA_REPO_SSH, "main", env=ssh)
        after = _git("rev-parse", "HEAD")
        return {"before": before, "after": after, "changed": before != after}

    @task.short_circuit
    def has_new_data(sync: dict) -> bool:
        """Skip the rebuild when nothing new arrived, unless the run was triggered by hand."""
        run_type = str(get_current_context()["dag_run"].run_type).lower()
        return sync["changed"] or "manual" in run_type

    @task.bash(cwd=RADAR_HOME)
    def load_topdev() -> str:
        return f"{VENV}/python -m load.topdev"

    @task.bash(cwd=RADAR_HOME)
    def load_careerlink() -> str:
        return f"{VENV}/python -m load.careerlink"

    @task.bash(cwd=f"{RADAR_HOME}/dbt")
    def dbt_build() -> str:
        # same thresholds as the daily cloud run; a failing test stops the downstream refresh
        return (f"{VENV}/dbt build --profiles-dir . --target-path /tmp/dbt-target "
                "--vars '{min_daily_jobs: 10, max_data_age_days: 2}'")

    @task.bash(cwd=RADAR_HOME)
    def build_site_preview() -> str:
        return f"{VENV}/python -m publish.build_site --out _site"

    @task.bash(cwd=RADAR_HOME)
    def refresh_metabase() -> str:
        return f'{VENV}/python -c "import refresh; print(refresh.step_dashboard(False))"'

    sync = sync_raw_data()
    gate = has_new_data(sync)
    loads = [load_topdev(), load_careerlink()]
    build = dbt_build()
    gate >> loads >> build >> [build_site_preview(), refresh_metabase()]


job_radar_daily()
