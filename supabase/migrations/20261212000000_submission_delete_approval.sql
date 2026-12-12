-- Submission deletion with maintenance approval.
-- Additive only: no existing table, column or row is altered or dropped.
--   * maintenance: deletes a submission directly (after UI confirmation).
--   * admin: files a delete request; maintenance approves or rejects it.
-- Every deleted submission is copied in full to private archive table first,
-- so a deletion can be restored by maintenance if needed.

-- ---------------------------------------------------------------- tables
create table if not exists public.submission_delete_requests (
  id uuid primary key default gen_random_uuid(),
  submission_id uuid references public.submissions (id) on delete set null,
  form_id uuid references public.forms (id) on delete set null,
  requested_by uuid references public.profiles (id) on delete set null,
  reason text check (reason is null or char_length(reason) <= 500),
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  decided_by uuid references public.profiles (id) on delete set null,
  decided_at timestamptz,
  created_at timestamptz not null default now()
);
create unique index if not exists submission_delete_requests_one_pending
  on public.submission_delete_requests (submission_id) where status = 'pending';
create index if not exists submission_delete_requests_status_idx
  on public.submission_delete_requests (status, created_at desc);

create table if not exists public.deleted_submissions_archive (
  id uuid primary key,                       -- original submission id
  form_id uuid,
  submission_row jsonb not null,             -- full original row, for restore
  deleted_by uuid references public.profiles (id) on delete set null,
  request_id uuid references public.submission_delete_requests (id) on delete set null,
  reason text,
  deleted_at timestamptz not null default now()
);

alter table public.submission_delete_requests enable row level security;
alter table public.deleted_submissions_archive enable row level security;
revoke all on public.submission_delete_requests, public.deleted_submissions_archive from anon, authenticated;
grant select on public.submission_delete_requests, public.deleted_submissions_archive to authenticated;

-- Maintenance sees every request; an admin sees the requests they filed.
drop policy if exists submission_delete_requests_read on public.submission_delete_requests;
create policy submission_delete_requests_read on public.submission_delete_requests
  for select to authenticated
  using (
    (select private.current_app_role()) = 'maintenance'
    or requested_by = (select auth.uid())
  );

drop policy if exists deleted_submissions_archive_read on public.deleted_submissions_archive;
create policy deleted_submissions_archive_read on public.deleted_submissions_archive
  for select to authenticated
  using ((select private.current_app_role()) = 'maintenance');

-- ---------------------------------------------------------------- internal delete
create or replace function private.archive_and_delete_submission(
  p_submission uuid,
  p_request uuid,
  p_reason text
)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_row public.submissions%rowtype;
  v_uid uuid := (select auth.uid());
begin
  select * into v_row from public.submissions where id = p_submission for update;
  if not found then
    raise exception 'Submission not found (it may already be deleted).' using errcode = 'P0002';
  end if;

  insert into public.deleted_submissions_archive (id, form_id, submission_row, deleted_by, request_id, reason)
    values (v_row.id, v_row.form_id, to_jsonb(v_row), v_uid, p_request, p_reason)
    on conflict (id) do nothing;

  update public.submission_delete_requests
     set status = 'approved', decided_by = v_uid, decided_at = now()
   where submission_id = p_submission and status = 'pending';

  delete from public.submissions where id = p_submission;

  -- audit detail never carries form answers
  insert into public.audit_events (actor_id, action, target_type, target_id, detail)
    values (v_uid, 'submission.deleted', 'submission', p_submission::text,
            jsonb_build_object('form_id', v_row.form_id, 'request_id', p_request, 'owner_id', v_row.user_id));
end;
$$;
revoke all on function private.archive_and_delete_submission(uuid, uuid, text) from public, anon, authenticated;

-- ---------------------------------------------------------------- RPC: maintenance direct delete
create or replace function public.delete_submission(p_submission uuid, p_reason text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
begin
  if private.current_app_role() is distinct from 'maintenance' then
    raise exception 'Only Maintenance accounts may delete submissions directly.' using errcode = '42501';
  end if;
  perform private.archive_and_delete_submission(p_submission, null, p_reason);
  return jsonb_build_object('ok', true, 'deleted', true, 'submission_id', p_submission);
end;
$$;
revoke all on function public.delete_submission(uuid, text) from public, anon;
grant execute on function public.delete_submission(uuid, text) to authenticated;

-- ---------------------------------------------------------------- RPC: admin requests delete
create or replace function public.request_submission_delete(p_submission uuid, p_reason text default null)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_form uuid;
  v_id uuid;
  v_uid uuid := (select auth.uid());
begin
  if private.current_app_role() is distinct from 'admin' then
    raise exception 'Only Admin accounts file delete requests.' using errcode = '42501';
  end if;
  select form_id into v_form from public.submissions where id = p_submission;
  if not found then
    raise exception 'Submission not found.' using errcode = 'P0002';
  end if;
  if not private.can_admin_view_form_reports(v_form) then
    raise exception 'You do not have access to this form''s submissions.' using errcode = '42501';
  end if;

  select id into v_id from public.submission_delete_requests
   where submission_id = p_submission and status = 'pending';
  if v_id is null then
    insert into public.submission_delete_requests (submission_id, form_id, requested_by, reason)
      values (p_submission, v_form, v_uid, nullif(btrim(p_reason), ''))
      returning id into v_id;
    insert into public.audit_events (actor_id, action, target_type, target_id, detail)
      values (v_uid, 'submission.delete_requested', 'submission', p_submission::text,
              jsonb_build_object('form_id', v_form, 'request_id', v_id));
  end if;
  return jsonb_build_object('ok', true, 'request_id', v_id, 'status', 'pending');
end;
$$;
revoke all on function public.request_submission_delete(uuid, text) from public, anon;
grant execute on function public.request_submission_delete(uuid, text) to authenticated;

-- ---------------------------------------------------------------- RPC: maintenance decides
create or replace function public.decide_submission_delete(p_request uuid, p_approve boolean)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_req public.submission_delete_requests%rowtype;
  v_uid uuid := (select auth.uid());
begin
  if private.current_app_role() is distinct from 'maintenance' then
    raise exception 'Only Maintenance accounts may approve or reject delete requests.' using errcode = '42501';
  end if;
  select * into v_req from public.submission_delete_requests where id = p_request for update;
  if not found or v_req.status <> 'pending' then
    raise exception 'Delete request not found or already decided.' using errcode = 'P0002';
  end if;

  if p_approve then
    if v_req.submission_id is null then
      update public.submission_delete_requests
         set status = 'approved', decided_by = v_uid, decided_at = now() where id = p_request;
    else
      perform private.archive_and_delete_submission(v_req.submission_id, p_request, v_req.reason);
    end if;
  else
    update public.submission_delete_requests
       set status = 'rejected', decided_by = v_uid, decided_at = now() where id = p_request;
    insert into public.audit_events (actor_id, action, target_type, target_id, detail)
      values (v_uid, 'submission.delete_rejected', 'submission', v_req.submission_id::text,
              jsonb_build_object('request_id', p_request));
  end if;
  return jsonb_build_object('ok', true, 'approved', p_approve, 'request_id', p_request);
end;
$$;
revoke all on function public.decide_submission_delete(uuid, boolean) from public, anon;
grant execute on function public.decide_submission_delete(uuid, boolean) to authenticated;
