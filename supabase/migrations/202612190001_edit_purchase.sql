begin;

alter table public.purchases
  add column revision integer not null default 0 check (revision >= 0);

create function public.edit_purchase(
  p_purchase uuid, p_revision integer, p_expected_charge text, p_items jsonb
) returns void language plpgsql security definer set search_path = '' as $$
declare
  actor uuid;
  purchase public.purchases;
  buyer public.participants;
  line record;
  active_event text;
  priced jsonb := '[]';
  old_items jsonb;
  gross numeric := 0;
  available numeric;
  charged numeric;
begin
  actor := public.require_role(true);
  if jsonb_typeof(p_items) is distinct from 'array' then
    raise exception 'Selecciona artículos válidos.';
  end if;
  if jsonb_array_length(p_items) not between 1 and 100 or exists (
    select 1 from jsonb_array_elements(p_items) item
    where coalesce(item->>'quantity','') !~ '^[1-9][0-9]{0,5}$'
      or item->>'product_id' is null or item->>'expected_price' is null
  ) then raise exception 'Conserva de 1 a 100 artículos con cantidades válidas.'; end if;
  if jsonb_array_length(p_items) <> (
    select count(distinct (item->>'product_id')::uuid) from jsonb_array_elements(p_items) item
  ) then raise exception 'Hay artículos repetidos.'; end if;

  select * into purchase from public.purchases where id = p_purchase;
  if not found then raise exception 'Compra no encontrada.'; end if;
  -- Match the event and participant lock order used by confirmation and cancellation.
  select state into active_event from public.events where id = purchase.event_id for share;
  select * into buyer from public.participants where id = purchase.participant_id for update;
  select * into purchase from public.purchases where id = p_purchase for update;
  if active_event is distinct from 'active' or buyer.archived_at is not null
     or purchase.state is distinct from 'confirmed' then
    raise exception 'Solo se pueden editar compras confirmadas del evento activo.';
  end if;
  if purchase.revision is distinct from p_revision then
    raise exception 'La compra ya cambió. Vuelve al historial y ábrela de nuevo.';
  end if;

  perform 1 from public.products product where product.id in (
    select (item->>'product_id')::uuid from jsonb_array_elements(p_items) item
    union select product_id from public.purchase_items where purchase_id = p_purchase
  ) order by product.id for update;

  for line in
    select product.id, product.archived_at, product.active, product.stock,
      product.price as catalog_price, coalesce(old.product_name, product.name) as name,
      coalesce(old.unit_price, product.price) as price, coalesce(old.quantity,0) as old_qty,
      (item->>'quantity')::integer as qty, public.exact_hours(item->>'expected_price') as quoted
    from jsonb_array_elements(p_items) item
    left join public.products product on product.id = (item->>'product_id')::uuid
    left join public.purchase_items old on old.purchase_id = p_purchase and old.product_id = product.id
  loop
    if line.id is null or line.archived_at is not null or line.stock is null or line.price is null
       or (line.qty > line.old_qty and (not line.active or line.catalog_price is null)) then
      raise exception 'Un artículo no está disponible en esa cantidad.';
    end if;
    if line.price <> line.quoted then raise exception 'Cambió el precio de %. Revisa la compra.', line.name; end if;
    priced := priced || jsonb_build_object('product_id',line.id,'name',line.name,'qty',line.qty,'price',line.price);
    gross := gross + line.price * line.qty;
  end loop;

  available := buyer.balance + purchase.total - purchase.discount;
  charged := least(gross, available);
  if charged is distinct from public.exact_hours(p_expected_charge) then
    raise exception 'Cambió el saldo disponible. Revisa el cobro actualizado.';
  end if;

  select jsonb_agg(to_jsonb(item) order by item.product_id) into old_items
  from public.purchase_items item where item.purchase_id = p_purchase;
  perform set_config('caie.reason','Edición de compra',true);

  with stock_delta as (
    select coalesce(old.product_id, edited.product_id) as product_id,
      coalesce(old.quantity,0) - coalesce(edited.qty,0) as change
    from (select product_id,quantity from public.purchase_items where purchase_id = p_purchase) old
    full join jsonb_to_recordset(priced) as edited(product_id uuid, qty integer) using (product_id)
  )
  update public.products product set stock = product.stock + delta.change
  from stock_delta delta where product.id = delta.product_id and delta.change <> 0;

  delete from public.purchase_items
    where purchase_id = p_purchase and product_id not in (
      select item.product_id from jsonb_to_recordset(priced) as item(product_id uuid)
    );
  insert into public.purchase_items(purchase_id,product_id,product_name,quantity,unit_price)
    select p_purchase,item.product_id,item.name,item.qty,item.price
    from jsonb_to_recordset(priced) as item(product_id uuid, name text, qty integer, price numeric)
  on conflict (purchase_id,product_id) do update set quantity = excluded.quantity;

  update public.participants set balance = available - charged where id = buyer.id;
  update public.purchases set total = gross, discount = gross - charged,
    balance_after = available - charged, revision = revision + 1
  where id = p_purchase;
  insert into public.audit_log(table_name,record_id,operation,actor_id,reason,before_value,after_value)
    values('purchases',p_purchase,'UPDATE',actor,'Detalle de edición de compra',old_items,priced);
end $$;

revoke all on function public.edit_purchase(uuid,integer,text,jsonb) from public, anon, authenticated;
grant execute on function public.edit_purchase(uuid,integer,text,jsonb) to authenticated;

create or replace function public.open_store(p_operation text,p_params jsonb default '{}')
returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid; result jsonb;
 prior_sub text:=current_setting('request.jwt.claim.sub',true);
 prior_claims text:=current_setting('request.jwt.claims',true);
begin
 select actor_id into actor from caie_private.store_access where singleton and enabled;
 if actor is null then
  raise exception 'El acceso público a la tienda está cerrado.' using errcode='42501';
 end if;
 if p_params is null or jsonb_typeof(p_params)<>'object' then
  raise exception 'Parámetros de operación inválidos.';
 end if;
 perform set_config('request.jwt.claim.sub',actor::text,true);
 perform set_config('request.jwt.claims',jsonb_build_object('sub',actor,'role','authenticated')::text,true);
 case p_operation
  when 'app_snapshot' then result:=public.app_snapshot();
  when 'export_snapshot' then result:=public.export_snapshot();
  when 'confirm_purchase' then
   result:=public.confirm_purchase((p_params->>'p_participant')::uuid,(p_params->>'p_event')::uuid,(p_params->>'p_key')::uuid,p_params->'p_items');
  when 'edit_purchase' then
   perform public.edit_purchase((p_params->>'p_purchase')::uuid,(p_params->>'p_revision')::integer,p_params->>'p_expected_charge',p_params->'p_items');
  when 'cancel_purchase' then
   perform public.cancel_purchase((p_params->>'p_purchase')::uuid,p_params->>'p_reason');
  when 'admin_participant' then
   perform public.admin_participant((p_params->>'p_id')::uuid,p_params->>'p_name',p_params->>'p_group',p_params->>'p_balance',p_params->>'p_reason',p_params->>'p_expected_balance');
  when 'admin_product' then
   result:=to_jsonb(public.admin_product((p_params->>'p_id')::uuid,p_params->>'p_name',p_params->>'p_category',p_params->>'p_price',(p_params->>'p_stock')::integer,(p_params->>'p_active')::boolean,p_params->>'p_reason',(p_params->>'p_expected_stock')::integer,p_params->>'p_expected_price'));
  when 'admin_event' then
   result:=to_jsonb(public.admin_event((p_params->>'p_id')::uuid,p_params->>'p_name',(p_params->>'p_date')::date,p_params->>'p_action'));
  when 'initial_import' then
   result:=public.initial_import(p_params->>'p_fingerprint',p_params->'p_participants',p_params->'p_products');
  else raise exception 'Operación pública no disponible.' using errcode='42501';
 end case;
 -- Do not let this identity leak into another operation in the transaction.
 perform set_config('request.jwt.claim.sub',coalesce(prior_sub,''),true);
 perform set_config('request.jwt.claims',coalesce(prior_claims,''),true);
 return result;
exception when others then
 perform set_config('request.jwt.claim.sub',coalesce(prior_sub,''),true);
 perform set_config('request.jwt.claims',coalesce(prior_claims,''),true);
 raise;
end $$;

commit;
