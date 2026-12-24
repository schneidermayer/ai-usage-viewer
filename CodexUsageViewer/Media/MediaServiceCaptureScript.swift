import Foundation

enum MediaServiceCaptureScript {
    static let handlerName = "usageCapture"

    /// Only forward selected billing and identity fields
    /// on the provider's pages. Never send headers, cookies or OAuth URLs to Swift.
    static func source(for provider: MediaServiceProvider) -> String {
        #"""
        (() => {
          const allowed = u => u.protocol === 'https:' && \#(provider.apiHostSuffixes).some(
            h => u.hostname === h || u.hostname.endsWith('.' + h));
          if (!allowed(location) || window.__aiuvInstalled) return;
          window.__aiuvInstalled = true;
          const post = msg => {
            try { window.webkit.messageHandlers.\#(handlerName).postMessage(msg); } catch (_) {}
          };
          const provider = '\#(provider.rawValue)';
          const fields = new Set(`
            data result user profile email full_name username nickname display_name handle
            status subscription plan plan_name plan_type plan_key name tier subscription_type
            period period_start period_end billing_cycle billing_period current_period_start current_period_end
            cancel_on cancel_at cancel_at_period_end is_active is_paused is_past_due is_cancellation_requested
            is_cancel_inited expires_at renews_on renews_at next_billing_date subscription_anchor plan_ends_at
            plan_currency plan_currency_price total_credits_left remaining_credits credits_left credits credits_reset_at
            monthly_usage monthly_limit monthly_credits total_credits next_reset_time
            visuals_credits_left visuals_credits spin_credits credits_used credits_limit resets_at
            download_usage current_period_downloads_used current_period_downloads_limit
            features permitted used numPlanCredits planCreditsResetAt gpuCredits currentPlan planName
            pricePerSeatDollars purchasedSeats nextChargeAt expiresAt cancelAt usageRefreshAt billingCycle interval createdAt currentPeriodStart
            currentPeriodEnd planExpiration renewsAt creditBalance creditsBalance remainingCredits availableCredits
            monthlyCredits planCredits totalCredits creditLimit
            available_credits credit_balance balance subscription_credits total_plan_credits plan_credits credit_limit
            subscription_balance credits_balance on_demand_credits bonus_credits bonus_credits_expire_at next_credit_allocation_date
            vip_name vip_level_name vip_end vip_period_name is_vip items list product level_name in_effect sub_start sub_end sub_state sub_renew_time
            period_name gold all_gold used_gold monthly_reset_gold monthly_reset_total purchased_gold daily_reset_gold daily_reset_total
            monthly_reset_time gold_reset_at credit_info remain_credits credits_remaining left_credits credit points
            remain_points total_points vip_type member_level expire_time
          `.trim().split(/\s+/));
          if (provider === 'higgsfield') fields.add('workspace_id');
          if (provider === 'mureka') {
            for (const key of `inEffect levelName periodName subState subRenewTime subEnd vipEnd
                product_info stripe_info paypal_info stripeInfo paypalInfo`.split(/\s+/)) fields.add(key);
          }
          function filteredBody(json) {
            const teams = new WeakSet();
            return JSON.stringify(json, function(key, value) {
              if (provider === 'runway' && key === 'teams' && Array.isArray(value)) {
                for (const team of value) if (team && typeof team === 'object') teams.add(team);
                return value;
              }
              if (teams.has(this) && (key === 'teamName' || (key === 'id' && /^\d+$/.test(value)))) return value;
              return key === '' || Array.isArray(this) || fields.has(key) ? value : undefined;
            });
          }
          const endpoint = raw => {
            if (!raw) return;
            const url = new URL(raw, location.href);
            if (!allowed(url) || !\#(provider.usagePaths).some(p => url.pathname.toLowerCase().replace(/\/+$/, '').endsWith(p))) return;
            const team = provider === 'runway' && url.searchParams.get('asTeamId');
            return url.origin + url.pathname + (team && /^\d+$/.test(team) ? '?asTeamId=' + team : '');
          };
          const forward = (url, status, json) => {
            if (status === 401 || status === 403) return post({url, status, body: ''});
            if (status < 200 || status >= 300 || !json) return;
            if (provider === 'mureka' && 'code' in json && ![0, 200, '0', '200'].includes(json.code)) return;
            const body = filteredBody(json);
            if (body && body.length <= 524288) post({url, status, body});
          };
          const origFetch = window.fetch;
          window.fetch = function() {
            return origFetch.apply(this, arguments).then(res => {
              try {
                const url = endpoint(res.url);
                if (url) {
                  if (!res.ok) forward(url, res.status, null);
                  else res.clone().json().then(json => forward(url, res.status, json)).catch(() => {});
                }
              } catch (_) {}
              return res;
            });
          };
          const origSend = XMLHttpRequest.prototype.send;
          XMLHttpRequest.prototype.send = function() {
            this.addEventListener('load', function() {
              try {
                const url = endpoint(this.responseURL);
                if (!url) return;
                if (this.status >= 400) forward(url, this.status, null);
                else forward(url, this.status, this.responseType === 'json' ? this.response : JSON.parse(this.responseText));
              } catch (_) {}
            }, {once: true});
            return origSend.apply(this, arguments);
          };
          let lastEmail, lastUser, seeded = false;
          const identify = () => {
            const user = window.Clerk?.user;
            const email = user?.primaryEmailAddress?.emailAddress;
            if (window.Clerk?.loaded && ((lastUser && lastUser !== user?.id) || (!user && (seeded || lastEmail)))) {
              seeded = false;
              lastEmail = undefined;
              post({signedOut: true});
            }
            if (window.Clerk?.loaded) lastUser = user?.id;
            if (email && email !== lastEmail) { lastEmail = email; post({email}); }
          };
          \#(provider == .suno ? sunoBilling : "")
          window.addEventListener('load', identify);
          setInterval(identify, 1500);
        })();
        """#
    }

    // Suno can hydrate its billing query from a server-rendered Next.js record.
    // Read the referenced billing row and compare the public viewer metadata
    // in the page. Never forward viewer IDs, session data or unfiltered rows.
    private static let sunoBilling = #"""
    function initialBilling() {
      if (location.hostname !== 'suno.com' && location.hostname !== 'www.suno.com') return;
      if (window.Clerk?.loaded && !window.Clerk.user) return;
      const prefix = 'self.__next_f.push(';
      let stream = '';
      for (const script of document.scripts) {
        if (script.src) continue;
        const text = script.textContent.trim();
        if (!text.startsWith(prefix + '[1,')) continue;
        if (text.length + stream.length > 4194304) return;
        const chunk = JSON.parse(text.slice(prefix.length, text.lastIndexOf(')')));
        if (typeof chunk[1] === 'string') stream += chunk[1];
      }
      const rows = stream.split('\n');
      const props = rows.find(row => row.includes('"serverBillingInfo":"$@') && row.includes('"serverViewerIdentity":'));
      if (!props || props.indexOf('"serverViewerIdentity":') !== props.lastIndexOf('"serverViewerIdentity":')) return;
      const id = /"serverBillingInfo":"\$@([a-f0-9]+)"/.exec(props)?.[1];
      const rawViewer = /"serverViewerIdentity":(\{[^{}]{1,512}\})/.exec(props)?.[1];
      if (!id || !rawViewer) return;
      const viewer = JSON.parse(rawViewer);
      if (!viewer.userId || viewer.impersonating || viewer.sessionStatus !== 'user') return;
      const row = rows.find(line => line.startsWith(id + ':{'));
      if (!row) return;
      const seed = JSON.parse(row.slice(id.length + 1));
      let billingViewer = seed.viewer;
      if (typeof billingViewer === 'string') {
        const ref = /^\$([a-f0-9]+):viewer$/.exec(billingViewer);
        if (ref && props.includes('"serverSession":"$@' + ref[1] + '"')) {
          // Suno can reuse the leading viewer object on the session record.
          // Limit the match to that first field, never decode the rest of the record.
          const record = rows.find(line => line.startsWith(ref[1] + ':{"viewer":'));
          const raw = /^[a-f0-9]+:\{"viewer":(\{[^{}]{1,512}\})[,}]/.exec(record)?.[1];
          if (!raw) return;
          billingViewer = JSON.parse(raw);
        } else if (billingViewer.startsWith('$' + props.split(':', 1)[0] + ':') &&
                   billingViewer.endsWith(':serverViewerIdentity')) {
          const path = billingViewer.split(':').slice(1);
          if (path.length > 32) return;
          billingViewer = JSON.parse(props.slice(props.indexOf(':') + 1));
          for (const key of path) {
            if (!billingViewer || !Object.hasOwn(billingViewer, key)) return;
            billingViewer = billingViewer[key];
          }
        } else return;
      }
      if (billingViewer?.userId !== viewer.userId || billingViewer.impersonating ||
          billingViewer.sessionStatus !== viewer.sessionStatus || !seed.data || !Number.isFinite(seed.readAt)) return;
      const body = filteredBody(seed.data);
      if (body && body.length <= 524288) {
        identify();
        seeded = true;
        post({sunoBilling: body, readAt: seed.readAt});
      }
    }
    window.addEventListener('DOMContentLoaded', () => {
      try { initialBilling(); } catch (_) { /* Unrecognized page. Keep observing live requests. */ }
    }, {once: true});
    """#
}
