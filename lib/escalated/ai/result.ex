defmodule Escalated.Ai.Result do
  @moduledoc "One completion: the text, the token counts and the model that answered."
  defstruct [:text, :input_tokens, :output_tokens, :model]

  @type t :: %__MODULE__{
          text: String.t(),
          input_tokens: integer() | nil,
          output_tokens: integer() | nil,
          model: String.t() | nil
        }
end
