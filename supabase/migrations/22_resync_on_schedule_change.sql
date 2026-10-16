-- =====================================================================
-- 22_resync_on_schedule_change.sql
-- Editing a task's schedule now actually changes the checklist.
--
-- THE BUG
-- The nightly cron builds task instances 60 days ahead. When a task was
-- edited afterwards — Daily -> Weekly, a new day of the month, deactivated,
-- reassigned — only the definition in `tasks` changed. The rows already
-- generated from the OLD definition stayed exactly where they were.
--
-- So T603 was switched to "Weekly, Tuesday" on 4 Oct and still appeared
-- every day. The badge said W (it reads the current definition) while the
-- rows were daily (generated in August). Worse, mark_missed_instances then
-- closed the stale rows as 'missed', so the employee was marked down in the
-- report for days the task was no longer due. Changing someone's weekly off
-- had the same effect on their already-generated days.
--
-- THE FIX
-- 1. expected_instances() — the ONE definition of "which task is due for
--    whom on which day". The generator inserts from it; the resync below
--    deletes whatever disagrees with it. The schedule rule lives in exactly
--    one place, so the two can never drift apart.
-- 2. resync_instances() — for a task or an employee, from today onward:
--    removes pending rows the current schedule no longer wants, and adds
--    rows it now does. Finished work is never touched.
-- 3. Triggers on tasks and employees run the resync the moment a schedule
--    actually changes, whoever changes it — the admin screen, the SQL
--    editor, anything.
-- 4. A one-time repair of the rows already damaged, with every removed row
--    copied to task_instances_repair_backup first so it can be put back.
--
-- WHAT IS DELIBERATELY LEFT ALONE
--   * Finished work ('done'), always.
--   * Anything dated on or before the day of the edit. Before the edit the
--     old schedule was the real one; those rows were genuinely due.
--
-- Run in Supabase SQL Editor, Role = postgres, AFTER 21_report_aggregate.sql.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- 1. expected_instances — the schedule rule, once
--
--    Same rule generate_instances_for_date has used since migration 15:
--      * plant open that day (not a holiday)
--      * employee active, and not on their own weekly off
--      * task active and within its effective dates
--      * Daily: every such day
--      * Weekly: its day — or the next day, if its day is their weekly off
--      * Monthly: monthly_due_date(), clamped to month length and rolled
--        past holidays and their off day; previous month checked too, in
--        case the roll crossed a month boundary
--
--    Internal only: SECURITY DEFINER and not granted to anyone, because it
--    reads every employee's schedule.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.expected_instances(
  p_from    DATE,
  p_to      DATE,
  p_task_id INT DEFAULT NULL,
  p_emp_id  INT DEFAULT NULL
)
RETURNS TABLE(task_id INT, assigned_to INT, planned_date DATE)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT t.task_id, t.assigned_to, w.work_date
  FROM public.working_days w
  JOIN public.tasks t
    ON t.is_active
   AND t.effective_from <= w.work_date
   AND (t.effective_to IS NULL OR t.effective_to >= w.work_date)
   AND (p_task_id IS NULL OR t.task_id = p_task_id)
  JOIN public.employees e
    ON e.emp_id    = t.assigned_to
   AND e.is_active
   AND e.off_day  <> w.day_name
   AND (p_emp_id IS NULL OR e.emp_id = p_emp_id)
  WHERE w.work_date BETWEEN p_from AND p_to
    AND w.is_working
    AND (
          t.frequency = 'D'

       OR (t.frequency = 'W' AND (
             t.scheduled_day = w.day_name
          OR (t.scheduled_day = e.off_day
              AND w.day_name = public.next_day_name(e.off_day))
          ))

       OR (t.frequency = 'M' AND (
             w.work_date = public.monthly_due_date(t.scheduled_day_of_month, w.work_date, e.off_day)
          OR w.work_date = public.monthly_due_date(t.scheduled_day_of_month,
                             (w.work_date - INTERVAL '1 month')::date, e.off_day)
          ))
    );
$$;

REVOKE ALL ON FUNCTION public.expected_instances(DATE, DATE, INT, INT) FROM PUBLIC;

-- ---------------------------------------------------------------------
-- 2. The generator now inserts from expected_instances
--    Same signature and return shape, so the cron, admin_generate_instances
--    and admin_set_holiday all keep working unchanged.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.generate_instances_for_date(p_target_date DATE)
RETURNS TABLE(generated_count INT, target_date DATE, day_name VARCHAR)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_day_name VARCHAR(3);
  v_is_open  BOOLEAN;
  v_count    INT := 0;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.working_days wd WHERE wd.work_date = p_target_date) THEN
    PERFORM public.ensure_working_days(p_target_date + 365);
  END IF;

  SELECT wd.day_name, wd.is_working INTO v_day_name, v_is_open
  FROM public.working_days wd WHERE wd.work_date = p_target_date;

  IF v_day_name IS NULL THEN
    RAISE EXCEPTION 'Date % could not be added to the working_days calendar', p_target_date;
  END IF;

  IF NOT v_is_open THEN                -- company holiday: nobody works
    RETURN QUERY SELECT 0, p_target_date, v_day_name;
    RETURN;
  END IF;

  WITH inserted AS (
    INSERT INTO public.task_instances (task_id, assigned_to, planned_date, status)
    SELECT x.task_id, x.assigned_to, x.planned_date, 'pending'
    FROM public.expected_instances(p_target_date, p_target_date) x
    ON CONFLICT (task_id, assigned_to, planned_date) DO NOTHING
    RETURNING instance_id
  )
  SELECT COUNT(*)::INT INTO v_count FROM inserted;

  RETURN QUERY SELECT v_count, p_target_date, v_day_name;
END;
$$;

-- ---------------------------------------------------------------------
-- 3. resync_instances(task, employee)
--
--    From today (IST — Supabase runs on UTC, and before 05:30 IST
--    CURRENT_DATE is still yesterday) onward:
--      * delete pending rows the current schedule no longer produces
--      * insert rows it now produces, 60 days ahead like the cron
--    Pass a task, an employee, or neither for everything.
-- ---------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.resync_instances(INT, INT);

CREATE OR REPLACE FUNCTION public.resync_instances(
  p_task_id INT DEFAULT NULL,
  p_emp_id  INT DEFAULT NULL
)
RETURNS TABLE(removed INT, added INT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_today   DATE := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
  v_until   DATE;
  v_removed INT  := 0;
  v_added   INT  := 0;
BEGIN
  -- Rows can already exist up to ~60 days out; check all of them
  SELECT GREATEST(COALESCE(MAX(ti.planned_date), v_today), v_today + 60)
    INTO v_until
  FROM public.task_instances ti
  WHERE ti.planned_date >= v_today
    AND (p_task_id IS NULL OR ti.task_id     = p_task_id)
    AND (p_emp_id  IS NULL OR ti.assigned_to = p_emp_id);

  PERFORM public.ensure_working_days(v_until + 30);

  -- Filtered by task_id (not assignee) when a task is given, so a task
  -- moved to someone else also loses its rows on the old person's list.
  WITH expected AS MATERIALIZED (
    SELECT * FROM public.expected_instances(v_today, v_until, p_task_id, p_emp_id)
  ),
  gone AS (
    DELETE FROM public.task_instances ti
    WHERE ti.planned_date >= v_today
      AND ti.status IN ('pending', 'missed')
      AND (p_task_id IS NULL OR ti.task_id     = p_task_id)
      AND (p_emp_id  IS NULL OR ti.assigned_to = p_emp_id)
      AND NOT EXISTS (
        SELECT 1 FROM expected x
        WHERE x.task_id      = ti.task_id
          AND x.assigned_to  = ti.assigned_to
          AND x.planned_date = ti.planned_date
      )
    RETURNING 1
  )
  SELECT COUNT(*)::INT INTO v_removed FROM gone;

  WITH ins AS (
    INSERT INTO public.task_instances (task_id, assigned_to, planned_date, status)
    SELECT x.task_id, x.assigned_to, x.planned_date, 'pending'
    FROM public.expected_instances(v_today, v_today + 60, p_task_id, p_emp_id) x
    ON CONFLICT (task_id, assigned_to, planned_date) DO NOTHING
    RETURNING 1
  )
  SELECT COUNT(*)::INT INTO v_added FROM ins;

  RETURN QUERY SELECT v_removed, v_added;
END;
$$;

REVOKE ALL ON FUNCTION public.resync_instances(INT, INT) FROM PUBLIC;

-- ---------------------------------------------------------------------
-- 4. Triggers — resync the moment a schedule genuinely changes
--
--    WHEN ... IS DISTINCT FROM so a save that changes only the name or the
--    deadline time does not churn anything. Deadline time is excluded on
--    purpose: it moves when a task is due, not whether it exists that day.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.trg_resync_task()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  PERFORM public.resync_instances(p_task_id => NEW.task_id);
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.trg_resync_employee()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  PERFORM public.resync_instances(p_emp_id => NEW.emp_id);
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_tasks_resync_insert ON public.tasks;
CREATE TRIGGER trg_tasks_resync_insert
  AFTER INSERT ON public.tasks
  FOR EACH ROW EXECUTE FUNCTION public.trg_resync_task();

DROP TRIGGER IF EXISTS trg_tasks_resync_update ON public.tasks;
CREATE TRIGGER trg_tasks_resync_update
  AFTER UPDATE ON public.tasks
  FOR EACH ROW
  WHEN (   OLD.frequency              IS DISTINCT FROM NEW.frequency
        OR OLD.scheduled_day          IS DISTINCT FROM NEW.scheduled_day
        OR OLD.scheduled_day_of_month IS DISTINCT FROM NEW.scheduled_day_of_month
        OR OLD.effective_from         IS DISTINCT FROM NEW.effective_from
        OR OLD.effective_to           IS DISTINCT FROM NEW.effective_to
        OR OLD.is_active              IS DISTINCT FROM NEW.is_active
        OR OLD.assigned_to            IS DISTINCT FROM NEW.assigned_to)
  EXECUTE FUNCTION public.trg_resync_task();

DROP TRIGGER IF EXISTS trg_employees_resync ON public.employees;
CREATE TRIGGER trg_employees_resync
  AFTER UPDATE ON public.employees
  FOR EACH ROW
  WHEN (   OLD.off_day   IS DISTINCT FROM NEW.off_day
        OR OLD.is_active IS DISTINCT FROM NEW.is_active)
  EXECUTE FUNCTION public.trg_resync_employee();

-- ---------------------------------------------------------------------
-- 5. One-time repair of rows already damaged
--
--    Every removed row is copied here first. Not exposed through the API
--    (RLS on, no policies). To undo, copy rows back from it.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.task_instances_repair_backup (
  LIKE public.task_instances,
  repaired_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  reason      TEXT
);
ALTER TABLE public.task_instances_repair_backup ENABLE ROW LEVEL SECURITY;

-- 5a. Past rows. Precise on purpose — a row is removed only if ALL hold:
--       * not finished
--       * generated BEFORE the task / employee was last edited
--       * dated strictly AFTER the day of that edit
--       * not wanted by the current schedule
--     So a row that was genuinely due under the old schedule stays, and
--     a row that is still correct (e.g. the new day-5 monthly) stays.
CREATE TEMP TABLE _repair_past ON COMMIT DROP AS
SELECT ti.instance_id
FROM public.task_instances ti
JOIN public.tasks     t ON t.task_id = ti.task_id
JOIN public.employees e ON e.emp_id  = ti.assigned_to
CROSS JOIN LATERAL (SELECT GREATEST(t.updated_at, e.updated_at) AS edited_at) ed
WHERE ti.status IN ('pending', 'missed')
  AND ti.planned_date <  (NOW() AT TIME ZONE 'Asia/Kolkata')::date
  AND ti.planned_date >  (ed.edited_at AT TIME ZONE 'Asia/Kolkata')::date
  AND ti.created_at   <  ed.edited_at
  AND NOT EXISTS (
    SELECT 1 FROM public.expected_instances(ti.planned_date, ti.planned_date, ti.task_id) x
    WHERE x.assigned_to = ti.assigned_to
  );

INSERT INTO public.task_instances_repair_backup
SELECT ti.*, NOW(), 'stale after schedule edit (past) — migration 22'
FROM public.task_instances ti
WHERE ti.instance_id IN (SELECT instance_id FROM _repair_past);

DELETE FROM public.task_instances
WHERE instance_id IN (SELECT instance_id FROM _repair_past);

-- 5b. Today onward: back up what a full resync is about to remove, then
--     run it — removes every stale upcoming row and adds anything missing.
INSERT INTO public.task_instances_repair_backup
SELECT ti.*, NOW(), 'stale after schedule edit (upcoming) — migration 22'
FROM public.task_instances ti
WHERE ti.planned_date >= (NOW() AT TIME ZONE 'Asia/Kolkata')::date
  AND ti.status IN ('pending', 'missed')
  AND NOT EXISTS (
    SELECT 1 FROM public.expected_instances(
                    (NOW() AT TIME ZONE 'Asia/Kolkata')::date,
                    (SELECT MAX(planned_date) FROM public.task_instances)) x
    WHERE x.task_id = ti.task_id AND x.assigned_to = ti.assigned_to AND x.planned_date = ti.planned_date
  );

SELECT * FROM public.resync_instances();

COMMIT;

-- =====================================================================
-- CHECKS
-- =====================================================================

-- What the repair removed, per task. Undo: copy the rows back from the
-- backup table (drop the last two columns).
SELECT t.task_code, b.reason, COUNT(*) AS rows_removed,
       MIN(b.planned_date) AS first_date, MAX(b.planned_date) AS last_date
FROM public.task_instances_repair_backup b
JOIN public.tasks t ON t.task_id = b.task_id
GROUP BY t.task_code, b.reason
ORDER BY t.task_code, b.reason;

-- Must return no rows: every upcoming pending row matches its schedule.
-- SELECT ti.* FROM public.task_instances ti
-- WHERE ti.planned_date >= (NOW() AT TIME ZONE 'Asia/Kolkata')::date
--   AND ti.status = 'pending'
--   AND NOT EXISTS (SELECT 1 FROM public.expected_instances(ti.planned_date, ti.planned_date, ti.task_id) x
--                   WHERE x.assigned_to = ti.assigned_to);
