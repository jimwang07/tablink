export type ReceiptItem = {
  id: string;
  label: string;
  price_cents: number;
  quantity: number;
  position: number | null;
};

export type ReceiptAdjustment = {
  type: 'discount' | 'fee' | 'other';
  label: string;
  amount: number;
};

export type Receipt = {
  id: string;
  merchant_name: string | null;
  receipt_date: string | null;
  subtotal_cents: number;
  tax_cents: number;
  tip_cents: number;
  total_cents: number;
  raw_payload: {
    adjustments?: ReceiptAdjustment[];
  } | null;
  status: string;
};

export type ItemClaim = {
  id: string;
  item_id: string;
  participant_id: string;
  portion: number;
  amount_cents: number;
};

export type Participant = {
  id: string;
  display_name: string;
  emoji: string | null;
  color_token: string | null;
  role?: 'owner' | 'guest';
  payment_status?: string;
  /** True once some guest holds this participant's token. */
  is_claimed?: boolean;
};

export type OwnerProfile = {
  display_name: string | null;
  venmo_handle: string | null;
  cashapp_handle: string | null;
  paypal_handle: string | null;
};

export type GuestLinkError = 'invalid_link' | 'revoked' | 'expired' | 'unavailable';

/** Shape returned by the `guest_get_receipt` RPC (and every guest mutation RPC). */
export type GuestReceiptState = {
  receipt: Receipt;
  items: ReceiptItem[];
  claims: ItemClaim[];
  participants: Participant[];
  owner_profile: OwnerProfile | null;
  /** The caller's participant id when a valid guest token was supplied. */
  me: string | null;
};

export type GuestReceiptResponse = GuestReceiptState | { error: GuestLinkError };

/** Shape returned by `guest_join` and `guest_claim_participant`. */
export type GuestSessionResponse = {
  token: string;
  state: GuestReceiptResponse;
};

export function isGuestLinkError(value: GuestReceiptResponse): value is { error: GuestLinkError } {
  return 'error' in value;
}
