defmodule PauseAiCaWeb.AtddEvidence do
  @moduledoc false

  alias AcceptanceHarness.{BrowserEvidence, BrowserScreenshot}

  defdelegate reset!(title, scenarios, run_context), to: AcceptanceHarness.Evidence
  defdelegate record_step(name, title, description, metadata), to: AcceptanceHarness.Evidence
  defdelegate record_scenario_runtime(scenario, duration_ms), to: AcceptanceHarness.Evidence
  defdelegate mark_scenario_success!(scenario), to: AcceptanceHarness.Evidence

  def finalize! do
    AcceptanceHarness.Evidence.finalize!()

    if root = System.get_env("PAUSEAI_ATDD_PHASE_ROOT") do
      evidence = "tmp/atdd/evidence.json" |> File.read!() |> Jason.decode!()
      destination = Path.join(root, get_in(evidence, ["run", "id"]))
      File.cp_r!("tmp/atdd", destination)
    end
  end

  def capture_full_page(conn, filename, opts \\ []) do
    # With JavaScript disabled, Chromium never runs animation callbacks. Flush
    # layout only inside the capture script. Page scripts stay disabled.
    layout =
      if opts[:java_script_enabled] == false do
        "const requestAnimationFrame = fn => { document.documentElement.getBoundingClientRect(); fn() }"
      end

    conn =
      PhoenixTest.Playwright.evaluate(
        conn,
        """
        (async () => {
          #{layout}
          await (#{BrowserEvidence.pin_viewport_chrome_script()})();
          const header = document.querySelector('#site-header[data-acceptance-pinned-position]:has(nav details[open])');
          // A static header drops its z-index and paints an open menu behind the page.
          if (header?.style.position === 'static') {
            header.style.setProperty('position', 'relative', 'important');
          }
          // At document top, an open phone menu still needs its viewport-based width.
          const phoneMenu = header?.querySelector('details[open] > .section-menu-panel[data-acceptance-pinned-position]');
          if (phoneMenu?.style.position === 'absolute') {
            phoneMenu.style.setProperty('position', 'fixed', 'important');
          }
        })()
        """
      )

    try do
      captured =
        BrowserScreenshot.capture(
          conn,
          filename,
          &PhoenixTest.Playwright.screenshot(&1, &2, full_page: true)
        )

      File.write!(
        Path.join("tmp/atdd/screenshots", filename <> ".html"),
        scrub_html(page_html(conn))
      )

      PhoenixTest.Playwright.evaluate(
        conn,
        """
        ({width:document.documentElement.scrollWidth,height:document.documentElement.scrollHeight,
          boxes:[...document.querySelectorAll('#account-entry,#account-email-pending,#account-email-error,#save-progress-invitation,#signup-funnel,#mainstream-safety-context,#delivered-email,#signup-grid,#row-details,#signup-review,#batch-result,#volunteer-profile-form,#csv-mapping,#group-management,#crm-directory,#crm-record,#crm-comparison,#crm-addresses,#crm-origins,#crm-error,#mail-workspace,#mail-drafts,#mail-draft-form,#mail-error')]
          .filter(el=>el.getBoundingClientRect().height>0).map(el=>{const r=el.getBoundingClientRect();return {selector:'#'+el.id,x:r.x+scrollX,y:r.y+scrollY,width:r.width,height:r.height}})})
        """,
        &Process.put(:evidence_geometry, &1)
      )

      captured
    after
      PhoenixTest.Playwright.evaluate(
        conn,
        "(#{BrowserEvidence.unpin_viewport_chrome_script()})()"
      )
    end
  end

  # Preserve live choices in the saved HTML as well as the screenshot. The
  # original value attributes may still describe the page before the click.
  def capture_form_step(browser, filename, control, outcome, metadata, opts \\ []) do
    browser = capture_full_page(browser, filename, opts)
    html = captured_html(browser)
    File.write!(Path.join("tmp/atdd/screenshots", filename <> ".html"), html)
    record_step(filename, control, outcome, Map.put(metadata, "page_html", html))
    browser
  end

  defp captured_html(browser) do
    {:ok, html} =
      PlaywrightEx.Frame.evaluate(browser.frame_id,
        expression: ~S"""
        (() => {
          const snapshot = document.documentElement.cloneNode(true);
          const originals = [...document.querySelectorAll('input,textarea,select')];
          [...snapshot.querySelectorAll('input,textarea,select')].forEach((copy, index) => {
            const original = originals[index];
            if (copy.tagName === 'TEXTAREA') copy.textContent = original.value;
            else if (copy.tagName === 'SELECT') [...copy.options].forEach((option, i) => {
              if (original.options[i].selected) option.setAttribute('selected', 'selected');
              else option.removeAttribute('selected');
            });
            else {
              copy.setAttribute('value', original.value);
              if (original.checked) copy.setAttribute('checked', 'checked');
              else copy.removeAttribute('checked');
            }
          });
          snapshot.querySelectorAll('script').forEach(node => node.remove());
          snapshot.querySelectorAll('*').forEach(node => [...node.attributes].forEach(attr => {
            if (attr.name.startsWith('on') || attr.name.startsWith('phx-')) node.removeAttribute(attr.name);
          }));
          snapshot.querySelectorAll('form').forEach(form => form.removeAttribute('action'));
          snapshot.querySelectorAll('button,input[type=checkbox],input[type=radio],select').forEach(node => node.disabled = true);
          snapshot.querySelectorAll('input,textarea').forEach(node => node.readOnly = true);
          snapshot.querySelectorAll('a').forEach(node => { node.removeAttribute('href'); node.setAttribute('aria-disabled', 'true'); });
          return '<!doctype html>' + snapshot.outerHTML;
        })()
        """,
        timeout: 8_000
      )

    scrub_html(html)
  end

  def page_html(conn) do
    {:ok, html} = PlaywrightEx.Frame.content(conn.frame_id, timeout: 8_000)
    html
  end

  def scrub_html(html) do
    html =
      Regex.replace(
        ~r/<(?:meta|input)\b[^>]*(?:csrf-token|_csrf_token|user\[token\]|user\[flow\]|interac\[submission_token\]|name="token")[^>]*>/,
        html,
        fn tag ->
          Regex.replace(~r/(content|value)="[^"]*"/, tag, "\\1=\"REDACTED\"")
        end
      )

    html = Regex.replace(~r/data-phx-(session|static)="[^"]*"/, html, "data-phx-\\1=\"REDACTED\"")

    html = Regex.replace(~r{([?&](?:amp;)?token=)[^&"<>\s]+}, html, "\\1[REDACTED CAPABILITY]")

    Regex.replace(
      ~r{https?://[^\s"<>]+/(?:users/log-in/|letters/confirm/)[^\s"<>]+},
      html,
      "[REDACTED OWNERSHIP LINK]"
    )
  end

  def safe_url("data:" <> _), do: "mailbox://captured-test-delivery"

  def safe_url(url) do
    uri = URI.parse(url)
    uri = if String.starts_with?(uri.path || "", "/users/"), do: %{uri | query: nil}, else: uri

    uri =
      if String.starts_with?(uri.path || "", "/newsletters/"), do: %{uri | query: nil}, else: uri

    Regex.replace(
      ~r{(/(?:users/log-in|letters/confirm)/)[^?/#]+(?:\?[^#]*)?},
      URI.to_string(uri),
      "\\1[REDACTED OWNERSHIP LINK]"
    )
  end
end
