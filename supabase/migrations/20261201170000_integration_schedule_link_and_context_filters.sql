-- Assistant API fixes (1 dic 2026):
-- 1. movements.save kept dropping recurring_occurrence_id when correcting a programmed movement.
-- 2. POST /context with the liabilities block and filters.month failed with an unknown-field error.

create or replace function private.integration_read(p_action text,p_data jsonb) returns jsonb
language plpgsql stable set search_path='' as $$
declare actor uuid:=(select auth.uid()); result jsonb; today date; first_day date;
  relation_name text;
  key_name text:='id';
  page_limit integer:=least(100,greatest(1,coalesce((p_data->>'limit')::int,100)));
  after_id uuid:=nullif(p_data->>'after_id','')::uuid;
  more boolean;
  date_predicate text:='';
begin
  select (statement_timestamp() at time zone timezone)::date into today from public.profiles where id=actor;
  first_day:=date_trunc('month',today)::date;
  relation_name:=case p_action when 'entities' then 'account_entities' when 'categories' then 'categories'
    when 'distribution' then 'group_allocations' when 'targets' then 'financial_target_overview' when 'cards' then 'credit_card_profiles'
    when 'scheduled.rules' then 'recurring_rules' when 'scheduled.occurrences' then 'recurring_occurrences' else null end;
  if relation_name is not null then
    if p_action='cards' then key_name:='account_id'; end if;
    if p_action='scheduled.occurrences' then date_predicate:=' and scheduled_on between $4 and $5'; end if;
    execute format('select coalesce(jsonb_agg(to_jsonb(t)-''user_id'' order by t.%I),''[]'') from
      (select * from public.%I where user_id=$1 and ($2 is null or %I>$2)%s order by %I limit $3) t',key_name,relation_name,key_name,date_predicate,key_name)
      into result using actor,after_id,page_limit+1,coalesce((p_data->>'start_date')::date,today),coalesce((p_data->>'end_date')::date,today+31);
    more:=jsonb_array_length(result)>page_limit;
    if more then result:=result-page_limit; end if;
    return jsonb_build_object('items',result,'hasMore',more,'nextCursor',case when more then result->(page_limit-1)->>key_name else null end);
  end if;
  case p_action
  when 'profile' then
    select jsonb_build_object('timezone',timezone,'reportingCurrency','COP','today',today) into result from public.profiles where id=actor;
  when 'accounts' then
    with page as (select * from public.accounts where user_id=actor and (after_id is null or id>after_id) order by id limit page_limit+1),
    balances as (select account_id,sum(case when kind in ('income','transfer_in','adjustment_in') then amount else -amount end) amount from public.transactions where user_id=actor and account_id in (select id from page) group by account_id)
    select coalesce(jsonb_agg((to_jsonb(a)-'user_id')||jsonb_build_object('current_balance',a.initial_balance+coalesce(b.amount,0)) order by a.id),'[]') into result
      from page a left join balances b on b.account_id=a.id;
    more:=jsonb_array_length(result)>page_limit;
    if more then result:=result-page_limit; end if;
    return jsonb_build_object('items',result,'hasMore',more,'nextCursor',case when more then result->(page_limit-1)->>'id' else null end);
  when 'scheduled' then
    result:=jsonb_build_object('rules',private.integration_read('scheduled.rules',p_data),'occurrences',private.integration_read('scheduled.occurrences',p_data));
  else
    -- Context filters are shared by every block; liabilities has no month argument.
    if p_action='liabilities' then p_data:=coalesce(p_data,'{}')-'month'; end if;
    if p_action in ('summary','budget','simulation.seed') then p_data:=jsonb_build_object('month',coalesce((p_data->>'month')::date,first_day)); end if;
    if p_action='movements' then
      p_data:=coalesce(p_data,'{}')||jsonb_build_object('limit',least(100,greatest(1,coalesce((p_data->>'limit')::int,100))));
    end if;
    result:=private.integration_call(p_action,p_data,null);
  end case;
  return result;
end;
$$;

create or replace function private.integration_command(p_action text,p_data jsonb,p_operation uuid)
returns jsonb language plpgsql set search_path='' as $$
declare
  actor uuid:=(select auth.uid());
  source_account public.accounts%rowtype;
  destination public.accounts%rowtype;
  amount numeric;
  received numeric;
  rate numeric;
  base numeric;
  group_id uuid;
  rows jsonb;
  common jsonb;
  result jsonb;
  kind text;
begin
  if p_operation is null then raise sqlstate 'PT422' using message='Cada comando necesita un id UUID estable.'; end if;
  case p_action
  when 'account.create' then
    if p_data->>'account_type' in ('credit','loan') then raise sqlstate 'PT422' using message='Crea tarjetas o deudas con su comando especializado.'; end if;
    if p_data->>'currency_code'='USD' and coalesce((p_data->>'opening_exchange_rate')::numeric,0)<=0 then
      raise sqlstate 'PT422' using message='Indica la tasa COP por USD del saldo inicial.';
    end if;
    return private.integration_owned_write('accounts',jsonb_build_object('opening_balance_date',(now() at time zone (select timezone from public.profiles where id=actor))::date)||p_data,true);
  when 'scheduled.save' then
    if p_data ?| array['next_run_on','active','suspended_by_target'] then raise sqlstate 'PT422' using message='El comando contiene campos de programación internos.'; end if;
    if p_data->>'status'='archived' then
      raise sqlstate 'PT422' using message='Para archivar utiliza scheduled.archive.';
    end if;
    if p_data ? 'starts_on' then p_data:=jsonb_build_object('next_run_on',p_data->>'starts_on')||p_data; end if;
    if p_data ? 'status' then p_data:=p_data||jsonb_build_object('active',p_data->>'status'='active'); end if;
    return private.integration_owned_write('recurring_rules',p_data);
  when 'scheduled.archive' then
    update public.recurring_rules set status='archived',active=false,archived_at=now() where user_id=actor and id=(p_data->>'id')::uuid returning to_jsonb(recurring_rules.*)-'user_id' into result;
    if not found then raise sqlstate 'PT404' using message='No encontramos esta programación.'; end if;
    return result;
  when 'scheduled.occurrence' then
    if p_data->>'status' not in ('planned','skipped','cancelled') then raise sqlstate 'PT422' using message='El estado de la ocurrencia no es válido.'; end if;
    update public.recurring_occurrences set status=p_data->>'status',failure_reason=null where user_id=actor and id=(p_data->>'id')::uuid and status<>'posted' returning to_jsonb(recurring_occurrences.*)-'user_id' into result;
    if not found then raise sqlstate 'PT404' using message='La ocurrencia no está disponible para este cambio.'; end if;
    return result;
  when 'target-entry.save' then
    return private.integration_owned_write('financial_target_entries',p_data);
  when 'target-entry.delete' then
    delete from public.financial_target_entries where user_id=actor and id=(p_data->>'id')::uuid returning jsonb_build_object('id',id,'deleted',true) into result;
    if not found then raise sqlstate 'PT404' using message='No encontramos este aporte.'; end if;
    return result;
  when 'movement.record' then
    select * into source_account from public.accounts where user_id=actor and id=(p_data->>'account_id')::uuid and not archived;
    if not found then raise sqlstate 'PT422' using message='Selecciona una cuenta activa propia.'; end if;
    amount:=(p_data->>'amount')::numeric; kind:=p_data->>'kind';
    if amount is null or amount<=0 or amount>90000000000000 or amount<>round(amount,case when source_account.currency_code='USD' then 2 else 0 end) then raise sqlstate 'PT422' using message='El monto o su precisión no son válidos.'; end if;
    rate:=case when source_account.currency_code='COP' then 1 else (p_data->>'exchange_rate')::numeric end;
    if rate is null or rate<=0 then raise sqlstate 'PT422' using message='Indica la tasa histórica COP por USD.'; end if;
    if nullif(trim(p_data->>'description'),'') is null or p_data->>'occurred_on' is null then raise sqlstate 'PT422' using message='Indica descripción y fecha del movimiento.'; end if;
    common:=jsonb_build_object('description',p_data->>'description','occurred_on',(p_data->>'occurred_on')::date,
      'merchant',p_data->>'merchant','note',p_data->>'note','icon',p_data->>'icon',
      'base_currency_code','COP','exchange_rate_date',coalesce(p_data->>'exchange_rate_date',p_data->>'occurred_on'),
      'exchange_rate_source',case when source_account.currency_code='COP' then 'same_currency' else 'manual' end);
    base:=round(amount*rate,2);
    if kind='transfer' then
      select * into destination from public.accounts where user_id=actor and id=(p_data->>'destination_account_id')::uuid and not archived and id<>source_account.id;
      if not found then raise sqlstate 'PT422' using message='Selecciona otra cuenta propia activa como destino.'; end if;
      received:=case when destination.currency_code=source_account.currency_code then amount else (p_data->>'destination_amount')::numeric end;
      if received is null or received<=0 or received<>round(received,case when destination.currency_code='USD' then 2 else 0 end) then raise sqlstate 'PT422' using message='Indica el monto recibido en la moneda del destino.'; end if;
      if source_account.currency_code<>destination.currency_code and (
        coalesce((p_data->>'exchange_rate')::numeric,0)<=0 or
        abs((p_data->>'exchange_rate')::numeric * case when source_account.currency_code='USD' then amount else received end - case when source_account.currency_code='COP' then amount else received end)>1
      ) then raise sqlstate 'PT422' using message='La tasa y el monto recibido no coinciden. Registra cualquier comisión como gasto separado.'; end if;
      if source_account.currency_code='USD' and destination.currency_code='COP' then base:=received; rate:=received/amount; end if;
      group_id:=gen_random_uuid();
      rows:=jsonb_build_array(
        common||jsonb_build_object('id',p_operation,'account_id',source_account.id,'kind','transfer_out','amount',amount,'native_currency_code',source_account.currency_code,'base_amount',base,'exchange_rate',rate,'transfer_group_id',group_id),
        common||jsonb_build_object('id',gen_random_uuid(),'account_id',destination.id,'kind','transfer_in','amount',received,'native_currency_code',destination.currency_code,'base_amount',base,'exchange_rate',base/received,'exchange_rate_source',case when destination.currency_code='COP' then 'same_currency' else 'manual' end,'transfer_group_id',group_id));
    elsif kind in ('income','expense') then
      if not exists(select 1 from public.categories where user_id=actor and id=(p_data->>'category_id')::uuid and not archived and transaction_kind=kind) then raise sqlstate 'PT422' using message='Selecciona una subcategoría activa del tipo correcto.'; end if;
      rows:=jsonb_build_array(common||jsonb_build_object('id',p_operation,'account_id',source_account.id,'category_id',p_data->>'category_id','kind',kind,'amount',amount,'native_currency_code',source_account.currency_code,'base_amount',base,'exchange_rate',rate));
    else raise sqlstate 'PT422' using message='El tipo de movimiento no es válido.';
    end if;
    perform public.upsert_transactions_v3(p_operation,rows);
    return jsonb_build_object('movements',rows);
  else
    if p_action='movements.save' and (jsonb_typeof(p_data->'transactions')<>'array' or jsonb_array_length(p_data->'transactions')>100) then raise sqlstate 'PT422' using message='Guarda hasta cien apuntes por comando.'; end if;
    if p_action='movements.save' then
      -- The schedule link is server-owned: keep it on corrections and never accept it from the caller.
      select coalesce(jsonb_agg((entry.movement-'recurring_occurrence_id')||jsonb_build_object('recurring_occurrence_id',(
          select coalesce(existing.recurring_occurrence_id,occurrence.id)
          from public.transactions existing
          left join public.recurring_occurrences occurrence on occurrence.user_id=existing.user_id and occurrence.transaction_id=existing.id
          where existing.user_id=actor and existing.id=(entry.movement->>'id')::uuid
          limit 1)) order by entry.position),'[]'::jsonb)
        into rows
        from jsonb_array_elements(p_data->'transactions') with ordinality as entry(movement,position);
      p_data:=jsonb_set(p_data,'{transactions}',rows);
    end if;
    return private.integration_call(p_action,p_data,p_operation);
  end case;
end;
$$;

-- Repair corrections saved through the API before this fix: the occurrence still
-- points to its movement, but the movement lost its reverse schedule link.
update public.transactions movement
set recurring_occurrence_id=occurrence.id
from public.recurring_occurrences occurrence
where occurrence.user_id=movement.user_id
  and occurrence.transaction_id=movement.id
  and movement.recurring_occurrence_id is null
  and not exists(
    select 1 from public.transactions other
    where other.user_id=occurrence.user_id and other.recurring_occurrence_id=occurrence.id
  );
