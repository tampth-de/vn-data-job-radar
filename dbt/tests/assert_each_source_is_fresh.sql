-- Warning-level test: a single source has not been collected recently (e.g. the site
-- is blocking our runs). Does not block publishing; the daily summary and the public
-- page show each source's last successful run.
{{ config(severity='warn') }}

{% set max_age = var('max_data_age_days', none) %}

{% if max_age is not none %}
select source, max(dt) as last_run
from {{ source('raw', 'ingestion_runs') }}
group by source
having max(dt) < current_date - {{ max_age }}
{% else %}
select null::text as source, null::date as last_run where false
{% endif %}
