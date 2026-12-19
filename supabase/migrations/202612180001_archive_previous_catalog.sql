begin;

alter table public.participants add column archived_at timestamptz;
alter table public.products add column archived_at timestamptz;

alter table public.participants drop constraint participants_group_name_check;
alter table public.participants add constraint participants_group_name_check check (
  group_name in ('Pequeños', 'Medianos', 'Grandes', 'Mamás', 'Papás', 'Grandes 1', 'Grandes 2', 'Grandes 3')
);

-- Existing purchases retain references to their original participants and products.
create or replace function public.app_snapshot() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
 perform public.require_role();
 select jsonb_build_object(
 'profile',(select to_jsonb(p) from public.profiles p where p.id=auth.uid()),
 'operators',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'display_name',p.display_name,'role',p.role,'active',p.active)) from public.profiles p),'[]'),
 'events',coalesce((select jsonb_agg(to_jsonb(e) order by e.event_date desc,e.created_at desc) from public.events e),'[]'),
 'participants',coalesce((select jsonb_agg(to_jsonb(p)||jsonb_build_object('balance',p.balance::text,'purchased',exists(select 1 from public.purchases c join public.events e on e.id=c.event_id where e.state='active' and c.participant_id=p.id and c.state='confirmed')) order by p.name) from public.participants p where p.archived_at is null),'[]'),
 'products',coalesce((select jsonb_agg(to_jsonb(p)||jsonb_build_object('price',p.price::text) order by p.name) from public.products p where p.archived_at is null),'[]'),
 'purchases',coalesce((select jsonb_agg(to_jsonb(c)||jsonb_build_object('total',c.total::text,'balance_after',c.balance_after::text,'items',coalesce((select jsonb_agg(to_jsonb(i)||jsonb_build_object('unit_price',i.unit_price::text,'subtotal',i.subtotal::text) order by i.product_name) from public.purchase_items i where i.purchase_id=c.id),'[]')) order by c.created_at desc) from public.purchases c),'[]'),
 'audit',case when public.is_admin() then coalesce((select jsonb_agg(to_jsonb(a) order by a.id desc) from (select * from public.audit_log order by id desc limit 500) a),'[]') else '[]'::jsonb end,
 'captured_at',now()) into result;
 return result;
end $$;

alter policy participant_read on public.participants using (public.is_operator() and archived_at is null);
alter policy product_read on public.products using (public.is_operator() and archived_at is null);

-- Prevent an open checkout from a previous event from using archived records.
create function public.reject_archived_purchase_record() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_table_name = 'purchases' then
    if exists (
      select 1 from public.participants where id = new.participant_id and archived_at is not null
    ) then
      raise exception 'El participante pertenece a una jornada anterior. Actualiza la tienda.';
    end if;
  elsif exists (
    select 1 from public.products where id = new.product_id and archived_at is not null
  ) then
    raise exception 'El artículo pertenece a una jornada anterior. Actualiza la tienda.';
  end if;
  return new;
end $$;
revoke all on function public.reject_archived_purchase_record() from public, anon, authenticated;
create trigger reject_archived_purchase before insert on public.purchases
  for each row execute function public.reject_archived_purchase_record();
create trigger reject_archived_item before insert on public.purchase_items
  for each row execute function public.reject_archived_purchase_record();

commit;
