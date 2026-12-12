-- Delete (retire) a suspended user account without losing any data.
-- Additive only. A hard delete is NOT used: profiles -> submissions is ON DELETE CASCADE
-- (would wipe the user's submissions) and tickets/forms reference profiles without cascade.
-- Instead the account is marked deleted, hidden from the member list, and blocked from login.
-- All submissions, tickets and audit history stay intact.

alter table public.profiles add column if not exists deleted_at timestamptz;

create or replace function public.delete_user_account(p_user uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_caller public.app_role := private.current_app_role();
  v_uid uuid := (select auth.uid());
  v_target public.profiles%rowtype;
begin
  if v_caller is null or v_caller = 'user' then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if p_user = v_uid then
    raise exception 'You cannot delete your own account.' using errcode = '42501';
  end if;

  select * into v_target from public.profiles where id = p_user for update;
  if not found or v_target.deleted_at is not null then
    raise exception 'User not found or already deleted.' using errcode = 'P0002';
  end if;
  -- same rule as set_user_active: admins may only manage plain users
  if v_caller = 'admin' and v_target.role <> 'user' then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if v_target.is_active then
    raise exception 'Suspend (deactivate) the account before deleting it.' using errcode = 'P0001';
  end if;

  update public.profiles set deleted_at = now(), is_active = false where id = p_user;
  delete from public.admin_permissions where profile_id = p_user;

  -- block sign-in at the auth layer as well (is_active = false already blocks app access)
  begin
    update auth.users set banned_until = 'infinity' where id = p_user;
  exception when others then
    null;
  end;

  insert into public.audit_events (actor_id, action, target_type, target_id, detail)
    values (v_uid, 'user.deleted', 'profile', p_user::text,
            jsonb_build_object('role', v_target.role));

  return jsonb_build_object('ok', true, 'user_id', p_user, 'deleted', true);
end;
$$;
revoke all on function public.delete_user_account(uuid) from public, anon;
grant execute on function public.delete_user_account(uuid) to authenticated;
