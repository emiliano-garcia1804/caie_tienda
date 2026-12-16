begin;

-- Keep gross totals for reconciliation. Only the amount charged affects the balance.
alter table public.purchases
 add column discount numeric(12,3) not null default 0,
 add constraint purchases_discount_within_total check (discount >= 0 and discount <= total);

create or replace function public.confirm_purchase(p_participant uuid,p_event uuid,p_key uuid,p_items jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid; old_purchase public.purchases; person public.participants; prod public.products; item record;
 total_cost numeric:=0; discount_amount numeric; charged_amount numeric; purchase_id uuid; canonical jsonb; event_state text; receipt jsonb;
begin
 actor:=public.require_role();
 if p_key is null or p_participant is null or p_event is null or jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items) not between 1 and 100 then raise exception 'Selecciona productos válidos.'; end if;
 if exists(select 1 from jsonb_array_elements(p_items) v where jsonb_typeof(v)<>'object' or (v->>'quantity') !~ '^[1-9][0-9]{0,5}$' or not (v ? 'quantity' and v ? 'product_id' and v ? 'expected_price')) then raise exception 'Las cantidades deben ser enteras positivas.'; end if;
 if (select count(*) from jsonb_array_elements(p_items))<>(select count(distinct v->>'product_id') from jsonb_array_elements(p_items) v) then raise exception 'Hay productos repetidos.'; end if;
 if exists(select 1 from jsonb_array_elements(p_items) v where v ? 'new_product' and (v->'new_product'<>'true'::jsonb or length(trim(coalesce(v->>'new_name',''))) not between 1 and 200 or coalesce(v->>'new_category','') not in ('Hogar','Higiene','Bebés','Útiles escolares','Juguetes','Comida'))) then raise exception 'Escribe nombre y categoría válidos para el producto no listado.'; end if;
 select jsonb_agg(jsonb_build_object('product_id',(v->>'product_id')::uuid,'quantity',(v->>'quantity')::integer,'expected_price',public.exact_hours(v->>'expected_price')::text) || case when v->'new_product'='true'::jsonb then jsonb_build_object('new_product',true,'new_name',trim(v->>'new_name'),'new_category',v->>'new_category') else '{}'::jsonb end order by (v->>'product_id')::uuid) into canonical from jsonb_array_elements(p_items) v;
 canonical:=jsonb_build_object('participant',p_participant,'event',p_event,'items',canonical);
 perform pg_advisory_xact_lock(hashtextextended(p_key::text,0));
 select * into old_purchase from public.purchases where idempotency_key=p_key;
 if found then
  if old_purchase.operator_id<>actor or old_purchase.request<>canonical then raise exception 'Este identificador ya pertenece a otra operación.'; end if;
  return jsonb_build_object('id',old_purchase.id,'total',old_purchase.total::text,'discount',old_purchase.discount::text,'balance_after',old_purchase.balance_after::text,'state',old_purchase.state);
 end if;
 select state into event_state from public.events where id=p_event for share;
 if event_state is distinct from 'active' then raise exception 'El evento ya no está activo. Vuelve al inicio.'; end if;
 select * into person from public.participants where id=p_participant for update;
 if not found then raise exception 'Participante no encontrado.'; end if;
 -- Stable UUID order prevents opposing carts from deadlocking.
 for item in select (v->>'product_id')::uuid id,(v->>'quantity')::integer qty,public.exact_hours(v->>'expected_price') quoted,v details from jsonb_array_elements(p_items) v order by (v->>'product_id')::uuid loop
  select * into prod from public.products where id=item.id for update;
  if item.details->'new_product'='true'::jsonb then
   if found then raise exception 'El identificador del producto no listado ya existe. Vuelve a agregarlo.'; end if;
   perform set_config('caie.reason','Producto no listado agregado al confirmar compra; inventario por conciliar',true);
   insert into public.products(id,name,category,price,stock,active) values(item.id,trim(item.details->>'new_name'),item.details->>'new_category',item.quoted,0,true) returning * into prod;
  end if;
  if prod.id is null or not prod.active or prod.price is null or prod.stock is null then raise exception 'Un producto tiene información pendiente o no está disponible.'; end if;
  if prod.price<>item.quoted then raise exception 'El precio de % cambió. Revisa el carrito.',prod.name; end if;
  -- Negative stock records inventory discrepancies without blocking a purchase.
  total_cost:=total_cost+prod.price*item.qty;
 end loop;
 charged_amount:=least(total_cost,person.balance);
 discount_amount:=total_cost-charged_amount;
 perform set_config('caie.reason','Compra confirmada',true);
 insert into public.purchases(participant_id,event_id,operator_id,total,discount,balance_after,idempotency_key,request,participant_name,participant_group)
 values(p_participant,p_event,actor,total_cost,discount_amount,person.balance-charged_amount,p_key,canonical,person.name,person.group_name) returning id into purchase_id;
 for item in select (v->>'product_id')::uuid id,(v->>'quantity')::integer qty from jsonb_array_elements(p_items) v order by (v->>'product_id')::uuid loop
  select * into prod from public.products where id=item.id;
  insert into public.purchase_items(purchase_id,product_id,product_name,quantity,unit_price) values(purchase_id,item.id,prod.name,item.qty,prod.price);
  update public.products set stock=stock-item.qty where id=item.id;
 end loop;
 update public.participants set balance=balance-charged_amount where id=p_participant;
 receipt:=jsonb_build_object('id',purchase_id,'total',total_cost::text,'discount',discount_amount::text,'balance_after',(person.balance-charged_amount)::text,'state','confirmed');
 return receipt;
end $$;

create or replace function public.cancel_purchase(p_purchase uuid,p_reason text) returns void language plpgsql security definer set search_path='' as $$
declare actor uuid; c public.purchases; item record;
begin
 actor:=public.require_role(true);
 if p_reason is null or length(trim(p_reason))<3 then raise exception 'Escribe el motivo de anulación.'; end if;
 select * into c from public.purchases where id=p_purchase;
 if not found then raise exception 'Compra no encontrada.'; end if;
 perform 1 from public.events where id=c.event_id for share;
 perform 1 from public.participants where id=c.participant_id for update;
 select * into c from public.purchases where id=p_purchase for update;
 if c.state='cancelled' then raise exception 'Esta compra ya fue anulada.'; end if;
 for item in select * from public.purchase_items where purchase_id=c.id order by product_id loop
  perform 1 from public.products where id=item.product_id for update;
 end loop;
 perform set_config('caie.reason',trim(p_reason),true);
 update public.participants set balance=balance+(c.total-c.discount) where id=c.participant_id;
 for item in select * from public.purchase_items where purchase_id=c.id order by product_id loop
  -- Purchased products always have known stock; never discard it through admin edits.
  update public.products set stock=stock+item.quantity where id=item.product_id;
 end loop;
 update public.purchases set state='cancelled',cancelled_at=now(),cancelled_by=actor,cancellation_reason=trim(p_reason) where id=c.id;
end $$;

commit;
