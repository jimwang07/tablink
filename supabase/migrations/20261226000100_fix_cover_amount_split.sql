-- Fix "cover amount" splits on the guest page.
--
-- 1. Setting a cover amount now also updates the claim's portion, so the
--    recorded share of the item matches the money (previously a guest who
--    covered half of an item still counted as holding all of it).
-- 2. Rounding cents are no longer stranded: if the amount chosen leaves only
--    rounding dust unclaimed (at most half a cent per claim on the item, e.g.
--    three people each covering 1/3 of $10.00 = $3.33), the claim being set
--    absorbs it so the item adds up to its price.

create or replace function public.guest_set_claim_amount(
  p_short_code text,
  p_token text,
  p_item_id uuid,
  p_amount_cents integer
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public, extensions
as $$
declare
  v_participant public.receipt_participants;
  v_item public.receipt_items;
  v_claim_id uuid;
  v_others integer;
  v_claim_count integer;
  v_available integer;
  v_amount integer;
  v_qty numeric;
  v_portion numeric;
begin
  v_participant := public.guest_require_participant(p_short_code, p_token);
  if v_participant.payment_status = 'paid' then
    raise exception 'already_paid';
  end if;

  select * into v_item
    from public.receipt_items
   where id = p_item_id
     and receipt_id = v_participant.receipt_id
   for update;

  if not found then
    raise exception 'item_not_found';
  end if;

  select ic.id into v_claim_id
    from public.item_claims ic
   where ic.item_id = p_item_id
     and ic.participant_id = v_participant.id;

  if v_claim_id is null then
    raise exception 'claim_not_found';
  end if;

  select coalesce(sum(ic.amount_cents), 0), count(*)
    into v_others, v_claim_count
    from public.item_claims ic
   where ic.item_id = p_item_id
     and ic.participant_id <> v_participant.id;

  v_claim_count := v_claim_count + 1;
  v_available := greatest(0, v_item.price_cents - v_others);
  v_amount := least(greatest(1, coalesce(p_amount_cents, 0)), v_available);

  if v_amount <= 0 then
    raise exception 'item_fully_claimed';
  end if;

  -- Absorb rounding dust left by fractional splits.
  if v_others > 0 and (v_available - v_amount) * 2 <= v_claim_count then
    v_amount := v_available;
  end if;

  v_qty := case when v_item.quantity > 0 then v_item.quantity else 1 end;
  v_portion := case
    when v_item.price_cents > 0 then round((v_amount * v_qty) / v_item.price_cents, 4)
    else 1
  end;
  -- item_claims.portion must stay > 0 (numeric(10,4)).
  v_portion := greatest(v_portion, 0.0001);

  update public.item_claims
     set amount_cents = v_amount,
         portion = v_portion
   where id = v_claim_id;

  return public.guest_get_receipt(p_short_code, p_token);
end;
$$;

revoke all on function public.guest_set_claim_amount(text, text, uuid, integer) from public;
grant execute on function public.guest_set_claim_amount(text, text, uuid, integer) to anon, authenticated;
