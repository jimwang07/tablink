-- Lock down guest (anon) access.
--
-- Previously the anon role could read every shared receipt, participant,
-- claim, owner profile and active link on the platform, and could insert,
-- update or delete any participant/claim on any shared receipt.
--
-- Guests now go through SECURITY DEFINER functions that:
--   * require the share link's short code (the capability guests are given),
--   * identify the guest by a secret token issued on join (only its SHA-256
--     hash is stored), and
--   * perform claim math server-side with a row lock on the item, so two
--     guests cannot over-claim the same item concurrently.
--
-- Live updates for guests are delivered via Realtime broadcast on the public
-- topic `claim:<short_code>`; the payload carries no data, clients refetch
-- through guest_get_receipt.

-- 1. Remove anon table access ------------------------------------------------

drop policy if exists "Anyone can view shared receipts" on public.receipts;
drop policy if exists "Anyone can view items of shared receipts" on public.receipt_items;
drop policy if exists "Anyone can view participants of shared receipts" on public.receipt_participants;
drop policy if exists "Anyone can join shared receipts as participant" on public.receipt_participants;
drop policy if exists "Guests can update own payment status" on public.receipt_participants;
drop policy if exists "Anyone can view claims on shared receipts" on public.item_claims;
drop policy if exists "Anyone can manage claims on shared receipts" on public.item_claims;
drop policy if exists "Anyone can delete their claims on shared receipts" on public.item_claims;
drop policy if exists "Anyone can update claims on shared receipts" on public.item_claims;
drop policy if exists "Guests can view owner payment info for shared receipts" on public.user_profiles;
drop policy if exists "Anyone can view active receipt links" on public.receipt_links;

-- 2. Guest identity ------------------------------------------------------------

alter table public.receipt_participants
  add column if not exists guest_token_hash text;

create unique index if not exists receipt_participants_guest_token_hash_idx
  on public.receipt_participants(guest_token_hash)
  where guest_token_hash is not null;

-- 3. Internal helpers (not callable by clients) -------------------------------

create or replace function public.guest_link_receipt_id(
  p_short_code text,
  out o_receipt_id uuid,
  out o_error text
)
language plpgsql
stable
security definer
set search_path = public, extensions
as $$
declare
  v_link record;
  v_status receipt_status;
begin
  select rl.receipt_id, rl.expires_at, rl.revoked_at
    into v_link
    from public.receipt_links rl
   where rl.short_code = p_short_code;

  if not found then
    o_error := 'invalid_link';
    return;
  end if;

  if v_link.revoked_at is not null then
    o_error := 'revoked';
    return;
  end if;

  if v_link.expires_at is not null and v_link.expires_at <= now() then
    o_error := 'expired';
    return;
  end if;

  select r.status into v_status from public.receipts r where r.id = v_link.receipt_id;

  if v_status is null or v_status not in ('shared', 'partially_claimed', 'fully_claimed') then
    o_error := 'unavailable';
    return;
  end if;

  o_receipt_id := v_link.receipt_id;
end;
$$;

create or replace function public.guest_hash_token(p_token text)
returns text
language sql
immutable
set search_path = public, extensions
as $$
  select encode(digest(p_token, 'sha256'), 'hex');
$$;

create or replace function public.guest_require_participant(p_short_code text, p_token text)
returns public.receipt_participants
language plpgsql
stable
security definer
set search_path = public, extensions
as $$
declare
  v_link record;
  v_participant public.receipt_participants;
begin
  select * into v_link from public.guest_link_receipt_id(p_short_code);
  if v_link.o_error is not null then
    raise exception 'link_%', v_link.o_error;
  end if;

  if p_token is null or char_length(p_token) < 32 then
    raise exception 'invalid_guest_token';
  end if;

  select * into v_participant
    from public.receipt_participants rp
   where rp.receipt_id = v_link.o_receipt_id
     and rp.role = 'guest'
     and rp.guest_token_hash = public.guest_hash_token(p_token);

  if not found then
    raise exception 'invalid_guest_token';
  end if;

  return v_participant;
end;
$$;

-- 4. Guest API -------------------------------------------------------------------

-- Returns everything the guest page renders. Never exposes phone numbers,
-- token hashes or the raw parser payload. `me` is the caller's participant id
-- when a valid token is supplied.
create or replace function public.guest_get_receipt(p_short_code text, p_token text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, extensions
as $$
declare
  v_link record;
  v_receipt public.receipts;
  v_me uuid;
begin
  select * into v_link from public.guest_link_receipt_id(p_short_code);
  if v_link.o_error is not null then
    return jsonb_build_object('error', v_link.o_error);
  end if;

  select * into v_receipt from public.receipts where id = v_link.o_receipt_id;

  if p_token is not null and char_length(p_token) >= 32 then
    select rp.id into v_me
      from public.receipt_participants rp
     where rp.receipt_id = v_receipt.id
       and rp.role = 'guest'
       and rp.guest_token_hash = public.guest_hash_token(p_token);
  end if;

  return jsonb_build_object(
    'receipt', jsonb_build_object(
      'id', v_receipt.id,
      'merchant_name', v_receipt.merchant_name,
      'receipt_date', v_receipt.receipt_date,
      'subtotal_cents', v_receipt.subtotal_cents,
      'tax_cents', v_receipt.tax_cents,
      'tip_cents', v_receipt.tip_cents,
      'total_cents', v_receipt.total_cents,
      'raw_payload', jsonb_build_object(
        'adjustments', coalesce(v_receipt.raw_payload -> 'adjustments', '[]'::jsonb)
      ),
      'status', v_receipt.status
    ),
    'items', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'id', ri.id,
          'label', ri.label,
          'price_cents', ri.price_cents,
          'quantity', ri.quantity,
          'position', ri.position
        )
        order by ri.position nulls last, ri.created_at
      )
      from public.receipt_items ri
      where ri.receipt_id = v_receipt.id
    ), '[]'::jsonb),
    'claims', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'id', ic.id,
          'item_id', ic.item_id,
          'participant_id', ic.participant_id,
          'portion', ic.portion,
          'amount_cents', ic.amount_cents
        )
        order by ic.created_at
      )
      from public.item_claims ic
      join public.receipt_items ri on ri.id = ic.item_id
      where ri.receipt_id = v_receipt.id
    ), '[]'::jsonb),
    'participants', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'id', rp.id,
          'display_name', rp.display_name,
          'emoji', rp.emoji,
          'color_token', rp.color_token,
          'role', rp.role,
          'payment_status', rp.payment_status,
          'is_claimed', rp.guest_token_hash is not null
        )
        order by rp.created_at
      )
      from public.receipt_participants rp
      where rp.receipt_id = v_receipt.id
    ), '[]'::jsonb),
    'owner_profile', (
      select jsonb_build_object(
        'display_name', up.display_name,
        'venmo_handle', up.venmo_handle,
        'cashapp_handle', up.cashapp_handle,
        'paypal_handle', up.paypal_handle
      )
      from public.user_profiles up
      where up.user_id = v_receipt.owner_id
    ),
    'me', v_me
  );
end;
$$;

-- Join as a new guest. Returns the secret token (shown only once) and state.
create or replace function public.guest_join(
  p_short_code text,
  p_display_name text,
  p_phone text default null,
  p_emoji text default null,
  p_color_token text default null
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public, extensions
as $$
declare
  v_link record;
  v_name text := btrim(coalesce(p_display_name, ''));
  v_phone text := nullif(btrim(coalesce(p_phone, '')), '');
  v_emoji text := nullif(btrim(coalesce(p_emoji, '')), '');
  v_color text := nullif(btrim(coalesce(p_color_token, '')), '');
  v_token text;
begin
  select * into v_link from public.guest_link_receipt_id(p_short_code);
  if v_link.o_error is not null then
    raise exception 'link_%', v_link.o_error;
  end if;

  if char_length(v_name) = 0 or char_length(v_name) > 60 then
    raise exception 'invalid_name';
  end if;

  if v_phone is not null and char_length(v_phone) > 32 then
    raise exception 'invalid_phone';
  end if;

  if v_emoji is not null and char_length(v_emoji) > 16 then
    v_emoji := null;
  end if;

  if v_color is not null and v_color !~ '^#[0-9A-Fa-f]{6}$' then
    v_color := null;
  end if;

  v_token := encode(gen_random_bytes(32), 'hex');

  insert into public.receipt_participants (
    receipt_id, display_name, phone, emoji, color_token, role, guest_token_hash
  ) values (
    v_link.o_receipt_id, v_name, v_phone, v_emoji, v_color, 'guest', public.guest_hash_token(v_token)
  );

  return jsonb_build_object(
    'token', v_token,
    'state', public.guest_get_receipt(p_short_code, v_token)
  );
end;
$$;

-- Take over a guest row that has never been claimed (e.g. a name the host
-- added from the app, or a guest who joined before tokens existed). Each row
-- can be claimed exactly once.
create or replace function public.guest_claim_participant(p_short_code text, p_participant_id uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public, extensions
as $$
declare
  v_link record;
  v_token text;
  v_updated integer;
begin
  select * into v_link from public.guest_link_receipt_id(p_short_code);
  if v_link.o_error is not null then
    raise exception 'link_%', v_link.o_error;
  end if;

  v_token := encode(gen_random_bytes(32), 'hex');

  update public.receipt_participants
     set guest_token_hash = public.guest_hash_token(v_token)
   where id = p_participant_id
     and receipt_id = v_link.o_receipt_id
     and role = 'guest'
     and guest_token_hash is null;

  get diagnostics v_updated = row_count;
  if v_updated = 0 then
    raise exception 'participant_unavailable';
  end if;

  return jsonb_build_object(
    'token', v_token,
    'state', public.guest_get_receipt(p_short_code, v_token)
  );
end;
$$;

-- Claim an item (default share of what's left) or unclaim it if already claimed.
create or replace function public.guest_toggle_claim(p_short_code text, p_token text, p_item_id uuid)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public, extensions
as $$
declare
  v_participant public.receipt_participants;
  v_item public.receipt_items;
  v_existing_id uuid;
  v_qty numeric;
  v_claimed_portion numeric;
  v_claimed_amount integer;
  v_remaining_portion numeric;
  v_remaining_amount integer;
  v_amount integer;
  v_portion numeric;
begin
  v_participant := public.guest_require_participant(p_short_code, p_token);
  if v_participant.payment_status = 'paid' then
    raise exception 'already_paid';
  end if;

  -- Serialize all claim changes on this item.
  select * into v_item
    from public.receipt_items
   where id = p_item_id
     and receipt_id = v_participant.receipt_id
   for update;

  if not found then
    raise exception 'item_not_found';
  end if;

  select ic.id into v_existing_id
    from public.item_claims ic
   where ic.item_id = p_item_id
     and ic.participant_id = v_participant.id;

  if v_existing_id is not null then
    delete from public.item_claims where id = v_existing_id;
  else
    v_qty := case when v_item.quantity > 0 then v_item.quantity else 1 end;

    select coalesce(sum(ic.portion), 0), coalesce(sum(ic.amount_cents), 0)
      into v_claimed_portion, v_claimed_amount
      from public.item_claims ic
     where ic.item_id = p_item_id;

    v_remaining_portion := greatest(0, v_item.quantity - v_claimed_portion);
    v_remaining_amount := greatest(0, v_item.price_cents - v_claimed_amount);

    if v_remaining_portion > 0 then
      v_amount := least(round(v_item.price_cents / v_qty)::integer, v_remaining_amount);
    else
      v_amount := v_remaining_amount;
    end if;

    v_portion := case
      when v_item.price_cents > 0 then (v_amount * v_qty) / v_item.price_cents
      else 0
    end;
    if v_remaining_portion > 0 then
      v_portion := least(1, v_portion);
    end if;
    v_portion := round(v_portion, 4);

    if v_amount <= 0 or v_portion <= 0 then
      raise exception 'item_fully_claimed';
    end if;

    insert into public.item_claims (item_id, participant_id, portion, amount_cents)
    values (p_item_id, v_participant.id, v_portion, v_amount);
  end if;

  return public.guest_get_receipt(p_short_code, p_token);
end;
$$;

-- Change how many units of a multi-quantity item the guest is taking.
create or replace function public.guest_set_claim_portion(
  p_short_code text,
  p_token text,
  p_item_id uuid,
  p_portion numeric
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
  v_qty numeric;
  v_others numeric;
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

  select coalesce(sum(ic.portion), 0) into v_others
    from public.item_claims ic
   where ic.item_id = p_item_id
     and ic.participant_id <> v_participant.id;

  v_portion := round(
    least(greatest(0, coalesce(p_portion, 0)), greatest(0, v_item.quantity - v_others)),
    4
  );

  if v_portion <= 0 then
    delete from public.item_claims where id = v_claim_id;
  else
    v_qty := case when v_item.quantity > 0 then v_item.quantity else 1 end;
    update public.item_claims
       set portion = v_portion,
           amount_cents = round((v_item.price_cents * v_portion) / v_qty)::integer
     where id = v_claim_id;
  end if;

  return public.guest_get_receipt(p_short_code, p_token);
end;
$$;

-- Change how much of an item the guest is covering (e.g. half).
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
  v_amount integer;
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

  select coalesce(sum(ic.amount_cents), 0) into v_others
    from public.item_claims ic
   where ic.item_id = p_item_id
     and ic.participant_id <> v_participant.id;

  v_amount := least(greatest(1, coalesce(p_amount_cents, 0)), greatest(0, v_item.price_cents - v_others));

  if v_amount <= 0 then
    raise exception 'item_fully_claimed';
  end if;

  update public.item_claims set amount_cents = v_amount where id = v_claim_id;

  return public.guest_get_receipt(p_short_code, p_token);
end;
$$;

-- Mark the calling guest as paid.
create or replace function public.guest_mark_paid(
  p_short_code text,
  p_token text,
  p_method text,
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
  v_total integer;
  v_method text;
begin
  v_participant := public.guest_require_participant(p_short_code, p_token);

  select r.total_cents into v_total from public.receipts r where r.id = v_participant.receipt_id;

  v_method := case
    when p_method in ('venmo', 'cashapp', 'paypal', 'manual') then p_method
    else 'manual'
  end;

  update public.receipt_participants
     set payment_status = 'paid',
         paid_at = now(),
         payment_method = v_method,
         payment_amount_cents = least(greatest(0, coalesce(p_amount_cents, 0)), coalesce(v_total, 0))
   where id = v_participant.id
     and payment_status <> 'paid';

  return public.guest_get_receipt(p_short_code, p_token);
end;
$$;

-- 5. Privileges ------------------------------------------------------------------

revoke all on function public.guest_link_receipt_id(text) from public, anon, authenticated;
revoke all on function public.guest_require_participant(text, text) from public, anon, authenticated;
revoke all on function public.guest_hash_token(text) from public, anon, authenticated;

revoke all on function public.guest_get_receipt(text, text) from public;
revoke all on function public.guest_join(text, text, text, text, text) from public;
revoke all on function public.guest_claim_participant(text, uuid) from public;
revoke all on function public.guest_toggle_claim(text, text, uuid) from public;
revoke all on function public.guest_set_claim_portion(text, text, uuid, numeric) from public;
revoke all on function public.guest_set_claim_amount(text, text, uuid, integer) from public;
revoke all on function public.guest_mark_paid(text, text, text, integer) from public;

grant execute on function public.guest_get_receipt(text, text) to anon, authenticated;
grant execute on function public.guest_join(text, text, text, text, text) to anon, authenticated;
grant execute on function public.guest_claim_participant(text, uuid) to anon, authenticated;
grant execute on function public.guest_toggle_claim(text, text, uuid) to anon, authenticated;
grant execute on function public.guest_set_claim_portion(text, text, uuid, numeric) to anon, authenticated;
grant execute on function public.guest_set_claim_amount(text, text, uuid, integer) to anon, authenticated;
grant execute on function public.guest_mark_paid(text, text, text, integer) to anon, authenticated;

-- 6. Realtime: broadcast a data-free "changed" signal to guest pages ------------

create or replace function public.broadcast_guest_receipt_change()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row record;
  v_receipt_id uuid;
  v_short_code text;
begin
  if tg_op = 'DELETE' then
    v_row := old;
  else
    v_row := new;
  end if;

  if tg_table_name = 'receipts' then
    v_receipt_id := v_row.id;
  elsif tg_table_name = 'item_claims' then
    select ri.receipt_id into v_receipt_id from public.receipt_items ri where ri.id = v_row.item_id;
  else
    v_receipt_id := v_row.receipt_id;
  end if;

  if v_receipt_id is null then
    return null;
  end if;

  for v_short_code in
    select rl.short_code
      from public.receipt_links rl
     where rl.receipt_id = v_receipt_id
       and rl.revoked_at is null
       and (rl.expires_at is null or rl.expires_at > now())
  loop
    begin
      perform realtime.send(
        jsonb_build_object('table', tg_table_name),
        'changed',
        'claim:' || v_short_code,
        false
      );
    exception when others then
      -- Never let a realtime failure block the underlying write.
      null;
    end;
  end loop;

  return null;
end;
$$;

revoke all on function public.broadcast_guest_receipt_change() from public, anon, authenticated;

drop trigger if exists broadcast_guest_receipts on public.receipts;
create trigger broadcast_guest_receipts
  after update on public.receipts
  for each row execute function public.broadcast_guest_receipt_change();

drop trigger if exists broadcast_guest_receipt_items on public.receipt_items;
create trigger broadcast_guest_receipt_items
  after insert or update or delete on public.receipt_items
  for each row execute function public.broadcast_guest_receipt_change();

drop trigger if exists broadcast_guest_receipt_participants on public.receipt_participants;
create trigger broadcast_guest_receipt_participants
  after insert or update or delete on public.receipt_participants
  for each row execute function public.broadcast_guest_receipt_change();

drop trigger if exists broadcast_guest_item_claims on public.item_claims;
create trigger broadcast_guest_item_claims
  after insert or update or delete on public.item_claims
  for each row execute function public.broadcast_guest_receipt_change();
