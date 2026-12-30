defmodule Escalated.Services.Newsletter.ClickLink do
  @moduledoc """
  Decides where a click-tracking URL (`/escalated/n/c/:token?u=...&s=...`) may
  redirect: only to a link that was in the mail.

  Each tracked link is signed for its delivery with a random key, made on first
  use and kept in the settings table, so there is nothing to configure. An
  unsigned link, from mail sent before links were signed, works while the
  newsletter that went out with its token still contains it.
  """
  import Ecto.Query, only: [from: 2]

  alias Escalated.Schemas.{Contact, EscalatedSetting}
  alias Escalated.Schemas.Newsletter.{Newsletter, NewsletterDelivery, NewsletterTemplate}
  alias Escalated.Services.Newsletter.Renderer
  alias Escalated.Services.SettingsService

  @setting "newsletter.click_key"

  @doc "The signing key, created when there is none yet."
  def key! do
    SettingsService.get(@setting) || create_key!()
  end

  @doc "The signature of a tracked link to `url` in the delivery with `token`."
  def sign(key, token, url) do
    :crypto.mac(:hmac, :sha256, key, "newsletter-click|#{token}|#{url}")
    |> Base.encode16(case: :lower)
    |> binary_part(0, 32)
  end

  @doc "Whether a click with `token` and `signature` may be sent on to `url`."
  def allowed?(token, url, signature), do: signed?(token, url, signature) or mailed?(token, url)

  defp signed?(token, url, signature) when is_binary(signature) and signature != "" do
    case SettingsService.get(@setting) do
      nil -> false
      key -> Plug.Crypto.secure_compare(sign(key, token, url), signature)
    end
  end

  defp signed?(_token, _url, _signature), do: false

  defp mailed?(token, url) do
    repo = Escalated.repo()

    with %NewsletterDelivery{} = delivery <-
           repo.one(from(d in NewsletterDelivery, where: d.tracking_token == ^token)),
         %Newsletter{} = newsletter <- repo.get(Newsletter, delivery.newsletter_id),
         %Contact{} = contact <- repo.get(Contact, delivery.contact_id) do
      template =
        if newsletter.template_id, do: repo.get(NewsletterTemplate, newsletter.template_id)

      # The template counts when the body or the theme comes from it.
      used = if is_nil(newsletter.body_markdown) or is_nil(newsletter.theme), do: template

      not changed_since?([newsletter, contact, used], delivery) and
        links_to?(url, delivery, newsletter, contact, template)
    else
      _ -> false
    end
  end

  # The contact or theme may have changed so that the mail no longer renders;
  # it then vouches for no link.
  defp links_to?(url, delivery, newsletter, contact, template) do
    Renderer.links_to?(url, delivery, newsletter, contact, template)
  rescue
    _ -> false
  end

  # What was edited after the mail went out no longer says what was in it.
  defp changed_since?(sources, delivery) do
    mailed_at = mailed_at(delivery)

    is_nil(mailed_at) or
      Enum.any?(sources, &(&1 && DateTime.compare(&1.updated_at, mailed_at) == :gt))
  end

  # nil while the mail has not gone out: planning a delivery sends nothing.
  defp mailed_at(%{sent_at: nil, status: status, created_at: created_at}),
    do: if(status in ~w(sent bounced complained), do: created_at)

  defp mailed_at(%{sent_at: sent_at}), do: sent_at

  # Two processes may get here together: the first row stays and both read it.
  defp create_key! do
    %EscalatedSetting{}
    |> EscalatedSetting.changeset(%{
      key: @setting,
      value: :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower),
      type: "string",
      group: "newsletter"
    })
    |> Escalated.repo().insert!(Escalated.Repo.ignore_duplicates([:key]))

    SettingsService.get(@setting) || raise "The newsletter click key could not be saved."
  end
end
