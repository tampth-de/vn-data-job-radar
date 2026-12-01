-- One row per job ad per source ever seen, with its lifecycle and latest attributes.
-- The same ad on two job boards gives two rows sharing one posting_key
-- (see int_job_identity): count postings with count(distinct posting_key).
--   first_seen_date / last_seen_date : from the daily snapshots
--   is_active                        : seen in its source's most recent run (per source, so a
--                                      failed run of one site does not "close" all its jobs)
-- Salaries are converted to VND per month with fixed rates from the fx_rates seed.

with snapshots as (
    select * from {{ ref('int_job_snapshots_classified') }}
),

lifecycle as (
    select
        job_key,
        min(snapshot_date)            as first_seen_date,
        max(snapshot_date)            as last_seen_date,
        count(distinct snapshot_date) as days_seen
    from snapshots
    group by job_key
),

latest_run_per_source as (
    -- A source that has not been collected for more than `source_stale_after_days`
    -- (blocked, broken) no longer vouches for its jobs being open: none count as active.
    select
        source,
        max(snapshot_date) as max_date,
        max(snapshot_date) >= (select max(snapshot_date) from snapshots)
                              - {{ var('source_stale_after_days', 3) }} as is_fresh
    from snapshots
    group by source
),

latest as (
    select distinct on (job_key) *
    from snapshots
    order by job_key, snapshot_date desc
),

levels as (
    -- a job can list several levels ("Chuyên viên, Chuyên viên cấp cao"): keep the range
    select
        l.job_key,
        min(m.level_rank) filter (where m.level_rank > 0) as level_rank_min,
        max(m.level_rank) filter (where m.level_rank > 0) as level_rank_max,
        array_agg(distinct m.level_en) filter (where m.level_en is not null) as levels_en
    from latest l
    cross join lateral unnest(l.levels_vi) as lv(level_vi)
    left join {{ ref('topdev_level_map') }} m on m.level_vi = lv.level_vi
    group by l.job_key
)

select
    l.source,
    l.job_key,
    l.job_id,
    -- cross-source dedup: count postings with count(distinct posting_key)
    l.posting_key,
    l.posting_key = l.job_key                      as is_canonical,
    case when l.posting_key <> l.job_key then l.posting_key end as duplicate_of,
    idn.matched_job_key                            as same_posting_on,
    idn.match_title_similarity,
    l.title,
    l.role_family,
    l.is_data_ai_role,
    l.category_name,
    l.company_id,
    l.company_name,
    l.job_url,
    l.provinces,
    l.provinces[1]                                 as primary_province,
    l.work_mode,
    l.skills,
    l.levels_vi,
    lv.levels_en,
    lv.level_rank_min,
    lv.level_rank_max,
    l.experience_years_min,
    l.experience_years_max,
    l.salary_is_negotiable,
    l.salary_is_masked,
    l.salary_currency,
    l.salary_text,
    round(l.salary_min_low  * fx.vnd_per_unit)     as salary_min_low_vnd,
    round(l.salary_max_high * fx.vnd_per_unit)     as salary_max_high_vnd,
    round(l.salary_estimate_min * fx.vnd_per_unit) as salary_estimate_min_vnd,
    round(l.salary_estimate_max * fx.vnd_per_unit) as salary_estimate_max_vnd,
    l.published_date,
    l.refreshed_date,
    l.valid_through_date,
    lc.first_seen_date,
    lc.last_seen_date,
    lc.days_seen,
    lc.last_seen_date = lr.max_date and lr.is_fresh as is_active,
    l.has_details,
    l.matched_keywords
from latest l
join lifecycle lc using (job_key)
join latest_run_per_source lr using (source)
join {{ ref('int_job_identity') }} idn using (job_key)
left join levels lv using (job_key)
left join {{ ref('fx_rates') }} fx on fx.currency = l.salary_currency
