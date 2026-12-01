-- Singular test (ERROR: blocks publishing): the data itself must be trustworthy.
--   * every source's latest committed run found at least `min_daily_jobs` unique jobs
--     (a sudden drop usually means the site changed or blocked us; scrapers already
--     refuse to commit empty runs, this is the second line of defence)
--   * daily pipeline only: at least ONE source ran within `max_data_age_days`
--     (if every source is stale, the whole pipeline is down)
-- One source being stale is only a warning (assert_each_source_is_fresh): the others
-- keep the site up to date, and its jobs stop counting as active after
-- `source_stale_after_days` (see fct_job_postings).
--   dbt build --vars '{min_daily_jobs: 10, max_data_age_days: 2}'

{% set min_jobs = var('min_daily_jobs', 1) %}
{% set max_age = var('max_data_age_days', none) %}

with latest as (
    select distinct on (source)
        source, dt, (manifest ->> 'unique_jobs')::int as unique_jobs
    from {{ source('raw', 'ingestion_runs') }}
    order by source, dt desc
)

select source, dt, 'too few jobs: ' || unique_jobs || ' < {{ min_jobs }}' as problem
from latest
where unique_jobs < {{ min_jobs }}

{% if max_age is not none %}
union all

select 'all sources', max(dt), 'stale: no source ran since ' || max(dt) as problem
from latest
having max(dt) < current_date - {{ max_age }}
{% endif %}
