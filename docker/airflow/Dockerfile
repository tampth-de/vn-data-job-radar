# Local orchestration image: Apache Airflow + the project's own dependencies.
FROM apache/airflow:3.3.2-python3.12

# git + ssh: the DAG pulls the private data repo with a read-only deploy key
USER root
RUN apt-get update \
 && apt-get install -y --no-install-recommends git openssh-client \
 && rm -rf /var/lib/apt/lists/*
USER airflow

# The project (dbt, psycopg2, httpx, ...) gets its own virtualenv, so its pins can never
# clash with Airflow's. DAG tasks call /home/airflow/radar-venv/bin/python and .../dbt.
COPY requirements.txt /tmp/radar-requirements.txt
RUN python -m venv /home/airflow/radar-venv \
 && /home/airflow/radar-venv/bin/pip install --no-cache-dir -r /tmp/radar-requirements.txt
