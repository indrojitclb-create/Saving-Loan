-- Holiday collection enforcement and opening-loan schedule rescheduling.
-- Apply after holiday_calendar.sql, daily_collection_posting.sql and opening_loan_balances.sql.

create or replace function public.can_post_collection(p_samity_id uuid,p_collection_date date)
returns boolean language plpgsql stable security definer set search_path=public as $$
declare v_role text; v_branch uuid; v_employee uuid;
begin
  if public.is_holiday_for_samity(p_samity_id,p_collection_date) then return false; end if;
  select role::text, branch_id, employee_id into v_role, v_branch, v_employee
  from public.profiles where id=auth.uid() and is_active=true;
  if v_role in ('main_admin','co_admin') then return true; end if;
  select branch_id into v_branch from public.samities where id=p_samity_id and status='active';
  if v_branch is null then return false; end if;
  if v_role='branch_manager' then
    return exists(select 1 from public.profiles p join public.samities s on s.id=p_samity_id
      where p.id=auth.uid() and p.is_active and p.branch_id=s.branch_id);
  elsif v_role='area_manager' then
    return exists(select 1 from public.profiles p join public.branches b on b.id=v_branch
      where p.id=auth.uid() and p.is_active and p.area_name=b.area_name);
  elsif v_role='co' then
    return exists(select 1 from public.profiles p
      join public.samity_employee_assignments a on a.employee_id=p.employee_id
      where p.id=auth.uid() and p.is_active and a.samity_id=p_samity_id
        and a.is_active and a.assigned_from<=p_collection_date
        and (a.assigned_to is null or a.assigned_to>=p_collection_date));
  end if;
  return false;
end $$;

drop trigger if exists daily_collection_sheets_holiday_guard on public.daily_collection_sheets;
create trigger daily_collection_sheets_holiday_guard
before insert or update of collection_date, samity_id on public.daily_collection_sheets
for each row execute function public.prevent_holiday_transaction();

drop trigger if exists opening_loan_schedule_holiday_guard on public.member_opening_loan_installment_schedule;
create trigger opening_loan_schedule_holiday_guard
before insert or update of due_date, opening_loan_id on public.member_opening_loan_installment_schedule
for each row execute function public.prevent_holiday_transaction();

drop trigger if exists opening_loan_transactions_holiday_guard on public.member_opening_loan_transactions;
create trigger opening_loan_transactions_holiday_guard
before insert or update of transaction_date, opening_loan_id on public.member_opening_loan_transactions
for each row execute function public.prevent_holiday_transaction();

create or replace function public.reschedule_all_active_opening_loan_installments()
returns void language plpgsql security definer set search_path=public as $$
declare v_loan record; v_row record; v_candidate date; v_previous date;
begin
  for v_loan in
    select l.id,m.samity_id
    from public.member_opening_loans l
    join public.members m on m.id=l.member_id
    where l.current_status='active'
  loop
    v_previous := null;
    for v_row in
      select id,due_date,installment_no,status
      from public.member_opening_loan_installment_schedule
      where opening_loan_id=v_loan.id and is_current=true
      order by installment_no
    loop
      v_candidate := v_row.due_date;
      if v_row.installment_no<=46 and v_row.status<>'paid' and v_row.due_date>=current_date then
        if v_previous is not null and v_candidate<=v_previous then v_candidate:=v_previous+7; end if;
        while public.is_holiday_for_samity(v_loan.samity_id,v_candidate) loop
          v_candidate:=v_candidate+7;
        end loop;
        update public.member_opening_loan_installment_schedule
        set due_date=v_candidate where id=v_row.id and due_date is distinct from v_candidate;
      end if;
      v_previous:=greatest(coalesce(v_previous,v_candidate),v_candidate);
    end loop;
    update public.member_opening_loans l
    set next_installment_date=(select min(s.due_date)
      from public.member_opening_loan_installment_schedule s
      where s.opening_loan_id=l.id and s.is_current=true and s.status<>'paid')
    where l.id=v_loan.id;
  end loop;
end $$;

create or replace function public.trigger_reschedule_after_holiday_change()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  perform public.reschedule_all_active_loan_installments();
  perform public.reschedule_all_active_opening_loan_installments();
  return null;
end $$;

select public.reschedule_all_active_opening_loan_installments();
