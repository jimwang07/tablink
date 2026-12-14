import { getSupabaseClient } from '@/lib/supabase';
import { ClaimPageClient } from './claim-client';
import { isGuestLinkError, type GuestLinkError, type GuestReceiptResponse } from './guest-types';

const LINK_ERROR_MESSAGES: Record<Exclude<GuestLinkError, 'unavailable'>, string> = {
  invalid_link: 'This link is invalid or has expired.',
  revoked: 'This link has been revoked.',
  expired: 'This link has expired.',
};

function ErrorCard({ title, message }: { title: string; message: string }) {
  return (
    <div className="tablink-guest-shell flex min-h-screen items-center justify-center px-4">
      <div className="tablink-card w-full max-w-md text-center">
        <div className="tablink-overline mb-3">Tablink</div>
        <div className="tablink-section-title mb-3">{title}</div>
        <p className="tablink-section-body">{message}</p>
      </div>
    </div>
  );
}

export default async function ClaimPage({
  params,
}: {
  params: Promise<{ receiptId: string }>;
}) {
  // The route segment is named `receiptId` for historical reasons; it holds the link's short code.
  const { receiptId: shortCode } = await params;
  const supabase = getSupabaseClient();

  const { data, error } = await supabase.rpc('guest_get_receipt', { p_short_code: shortCode });

  if (error || !data) {
    console.error('[claim] Failed to load receipt for link', {
      shortCode,
      code: error?.code,
      message: error?.message,
    });
    return <ErrorCard title="This link can't be opened" message="Unable to load this link right now. Please try again." />;
  }

  const state = data as GuestReceiptResponse;

  if (isGuestLinkError(state)) {
    if (state.error === 'unavailable') {
      return <ErrorCard title="Receipt unavailable" message="This receipt is not available for claiming." />;
    }
    return <ErrorCard title="This link can't be opened" message={LINK_ERROR_MESSAGES[state.error] ?? LINK_ERROR_MESSAGES.invalid_link} />;
  }

  return <ClaimPageClient shortCode={shortCode} initialState={state} />;
}
