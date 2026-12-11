defmodule Escalated.Ai.ProviderError do
  @moduledoc """
  A provider call failed. The message is safe to show an agent or admin: the
  provider's own error text (shortened), or a plain description of a timeout
  or an unreadable answer. It never contains the API key.
  """
  defexception [:message, :status]
end
