defmodule Escalated.Services.Newsletter.Renderer do
  @moduledoc """
  Renders a newsletter delivery to themed HTML.

  Stage 1: Markdown -> canonical HTML (host integrators register a
           renderer via `Application.put_env(:escalated, :newsletter_markdown_renderer, fun)`;
           defaults to a minimal escape+paragraph fallback).
  Stage 2: Theme wrapping via EEx (`<slug>.html.eex`).
  Stage 3: Optional click rewriting + tracking pixel injection.
  """

  alias Escalated.Services.Newsletter.ClickLink

  @allowed_schemes ~w(http https mailto tel)
  @entities %{"amp" => "&", "lt" => "<", "gt" => ">", "quot" => "\"", "apos" => "'"}

  @doc """
  The HTML of a delivery. Its links go through click tracking, signed for this
  delivery. Pass `tracked_links: false` for a page that is not the mail itself
  (a preview, a test mail, "view in browser"), whose links are then direct.
  """
  def render(delivery, newsletter, contact, template \\ nil, opts \\ []) do
    themed = render_untracked(delivery, newsletter, contact, template)

    if tracking_enabled?() do
      own = [unsubscribe_url(delivery), view_in_browser_url(delivery)]
      sign? = Keyword.get(opts, :tracked_links, true) and has_tracked_link?(themed, own)
      key = if sign?, do: ClickLink.key!()

      themed
      |> rewrite_links(delivery, own, key)
      |> inject_pixel(delivery)
    else
      themed
    end
  end

  @doc "Whether the delivery's HTML has a link to exactly `url`."
  def links_to?(url, delivery, newsletter, contact, template) do
    # Mail from older versions carries the address as it is written in the HTML.
    delivery
    |> render_untracked(newsletter, contact, template)
    |> any_link?(&(&1 == url or address(&1) == url))
  end

  defp has_tracked_link?(html, own) do
    any_link?(html, fn href ->
      href = address(href)
      scheme(href) in ["http", "https"] and not String.starts_with?(href, own)
    end)
  end

  defp any_link?(html, fun) do
    link_pattern()
    |> Regex.scan(html, capture: :all_but_first)
    |> Enum.any?(fn [_prefix, _quote, href] -> fun.(href) end)
  end

  defp render_untracked(delivery, newsletter, contact, template) do
    body_md = newsletter.body_markdown || (template && template.body_markdown) || ""
    theme_slug = newsletter.theme || (template && template.theme) || default_theme()

    body =
      body_md
      |> markdown_to_html()
      |> resolve_merge_fields(contact, delivery)

    render_theme(theme_slug, %{
      subject: newsletter.subject,
      body: body,
      unsubscribe_url: unsubscribe_url(delivery),
      view_in_browser_url: view_in_browser_url(delivery),
      brand: brand()
    })
  end

  def unsubscribe_url(delivery), do: "#{base_url()}/escalated/n/u/#{delivery.tracking_token}"
  def view_in_browser_url(delivery), do: "#{base_url()}/escalated/n/v/#{delivery.tracking_token}"

  # ----

  defp base_url, do: Escalated.Tenancy.PublicUrl.base()

  defp default_theme, do: Application.get_env(:escalated, :newsletter_default_theme, "default")
  defp tracking_enabled?, do: Application.get_env(:escalated, :newsletter_tracking_enabled, true)

  defp brand do
    %{
      name: Application.get_env(:escalated, :app_name, "Support"),
      accent: Application.get_env(:escalated, :newsletter_brand_accent, "#2563eb"),
      logo_url: Application.get_env(:escalated, :newsletter_brand_logo_url),
      physical_address: Application.get_env(:escalated, :newsletter_brand_physical_address)
    }
  end

  defp markdown_to_html(md) do
    case Application.get_env(:escalated, :newsletter_markdown_renderer) do
      fun when is_function(fun, 1) ->
        fun.(md)

      _ ->
        escaped = md |> to_string() |> Plug.HTML.html_escape()
        "<p>" <> String.replace(escaped, ~r/\n{2,}/, "</p><p>") <> "</p>"
    end
  end

  defp resolve_merge_fields(html, contact, delivery) do
    Regex.replace(~r/\{\{\s*([a-zA-Z0-9_.]+)\s*\}\}/, html, fn _, path ->
      Plug.HTML.html_escape(resolve_path(String.trim(path), contact, delivery))
    end)
  end

  defp resolve_path("contact.name", contact, _d), do: to_string(Map.get(contact, :name) || "")

  defp resolve_path("contact.first_name", contact, _d) do
    case (Map.get(contact, :name) || "") |> to_string() |> String.split(" ", parts: 2) do
      [first | _] -> first
      _ -> ""
    end
  end

  defp resolve_path("contact.email", contact, _d), do: to_string(Map.get(contact, :email) || "")
  defp resolve_path("unsubscribe_url", _c, d), do: unsubscribe_url(d)
  defp resolve_path("view_in_browser_url", _c, d), do: view_in_browser_url(d)

  defp resolve_path("contact.metadata." <> key, contact, _d) do
    meta = Map.get(contact, :metadata) || %{}

    case Map.get(meta, key) do
      nil -> ""
      v -> to_string(v)
    end
  end

  defp resolve_path(_, _, _), do: ""

  defp render_theme(slug, assigns) do
    themes_dir = themes_dir()
    path = Path.join(themes_dir, "#{slug}.html.eex")
    path = if File.exists?(path), do: path, else: Path.join(themes_dir, "default.html.eex")
    body = assigns.body

    path
    |> EEx.eval_file(assigns: Map.put(assigns, :body, ""))
    |> String.replace("<!--ESCALATED_BODY-->", body)
  end

  defp themes_dir do
    Application.get_env(:escalated, :newsletter_themes_dir) ||
      Application.app_dir(:escalated, "priv/templates/newsletter_themes")
  end

  defp link_pattern, do: ~r/(<a\s[^>]*\bhref=)("|')(.*?)\2/i

  # `key` signs the tracked links; nil leaves them direct.
  defp rewrite_links(html, delivery, own, key) do
    Regex.replace(link_pattern(), html, fn full, prefix, quote, href ->
      rewrite_one_link(full, prefix, quote, href, own, {delivery, key})
    end)
  end

  defp rewrite_one_link(full, _prefix, _quote, "", _own, _tracking), do: full

  defp rewrite_one_link(full, prefix, quote, href, own, tracking) do
    href = address(href)

    if String.starts_with?(href, "#") do
      full
    else
      classify_and_rewrite(full, prefix, quote, href, scheme(href), own, tracking)
    end
  end

  # The address an `href` attribute stands for: `?a=1&amp;b=2` is `?a=1&b=2`.
  defp address(href) do
    Regex.replace(~r/&(?:(amp|lt|gt|quot|apos)|#0*(\d{1,3})|#[xX]0*([0-9a-fA-F]{1,2}));/, href, fn
      _, name, "", "" -> Map.fetch!(@entities, name)
      whole, "", decimal, "" -> character(whole, String.to_integer(decimal))
      whole, "", "", hex -> character(whole, String.to_integer(hex, 16))
    end)
  end

  # Visible ASCII only: nothing that could end a header line or hide in an address.
  defp character(_whole, code) when code in 0x21..0x7E, do: <<code>>
  defp character(whole, _code), do: whole

  defp scheme(href), do: href |> String.split(":", parts: 2) |> hd() |> String.downcase()

  defp classify_and_rewrite(_full, prefix, quote, _href, scheme, _own, _tracking)
       when scheme not in @allowed_schemes,
       do: "#{prefix}#{quote}##{quote}"

  defp classify_and_rewrite(full, _prefix, _quote, _href, scheme, _own, _tracking)
       when scheme in ["mailto", "tel"],
       do: full

  defp classify_and_rewrite(full, prefix, quote, href, _scheme, own, {delivery, key}) do
    if is_nil(key) or String.starts_with?(href, own) do
      full
    else
      token = delivery.tracking_token
      encoded = Base.url_encode64(href, padding: false)
      signature = ClickLink.sign(key, token, href)
      tracked = "#{base_url()}/escalated/n/c/#{token}?u=#{encoded}&amp;s=#{signature}"
      "#{prefix}#{quote}#{tracked}#{quote}"
    end
  end

  defp inject_pixel(html, delivery) do
    url = "#{base_url()}/escalated/n/o/#{delivery.tracking_token}.gif"
    pixel = "<img src=\"#{Plug.HTML.html_escape(url)}\" width=\"1\" height=\"1\" alt=\"\" />"

    if String.contains?(html, "</body>") do
      String.replace(html, "</body>", "#{pixel}</body>")
    else
      html <> pixel
    end
  end
end
