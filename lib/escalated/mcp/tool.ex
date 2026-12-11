defmodule Escalated.Mcp.Tool do
  @moduledoc """
  One MCP tool (docs/mcp.md). Tools run as the agent who owns the token: ticket
  lookups go through the ticket visibility the request installed and
  `Escalated.TicketVisibility.can_view?/2`, and writes go through the same
  services as the agent UI.

  A tool module `use`s this module and defines `name/0`, `title/0`,
  `description/0`, `properties/0` (the JSON Schema properties of its
  arguments, as escalated-laravel declares them), `rules/0` (how the
  arguments are validated) and `handle/2`. The rest have defaults.

  `rules/0` is a list of `{field, type, opts}` with `type` one of `:string`,
  `:boolean` or `:integer` and `opts` among `required: true`, `min:`, `max:`
  (characters for strings, the value for integers) and `in:` (allowed
  strings). Fields not listed are ignored.
  """

  alias Escalated.Mcp.ToolError
  alias Escalated.Schemas.Ticket
  alias Escalated.Services.TicketService

  @callback name() :: String.t()
  @callback title() :: String.t()
  @callback description() :: String.t()
  @callback properties() :: map()
  @callback required() :: [String.t()]
  @callback rules() :: [{String.t(), atom(), keyword()}]
  @callback annotations() :: map()
  @callback enabled?() :: boolean()
  @callback disabled_message() :: String.t()
  @callback permissions_for(map()) :: [String.t()]
  @callback visible_with?([String.t()]) :: boolean()
  @callback handle(map(), map()) :: map()

  defmacro __using__(_opts) do
    quote do
      @behaviour Escalated.Mcp.Tool

      import Escalated.Mcp.Tool, only: [find_ticket!: 2, error!: 1]

      @impl true
      def required, do: []

      @impl true
      def annotations, do: %{"readOnlyHint" => true, "openWorldHint" => false}

      @impl true
      def enabled?, do: true

      @impl true
      def disabled_message, do: "The #{name()} tool is turned off by your Escalated admin."

      @impl true
      def permissions_for(_arguments), do: ["ticket.view"]

      @impl true
      def visible_with?(granted), do: permissions_for(%{}) -- granted == []

      defoverridable required: 0,
                     annotations: 0,
                     enabled?: 0,
                     disabled_message: 0,
                     permissions_for: 1,
                     visible_with?: 1
    end
  end

  @doc "The tool as `tools/list` shows it."
  def definition(tool) do
    schema = %{
      "type" => "object",
      "properties" => tool.properties(),
      "additionalProperties" => false
    }

    schema =
      if tool.required() == [], do: schema, else: Map.put(schema, "required", tool.required())

    %{
      "name" => tool.name(),
      "title" => tool.title(),
      "description" => tool.description(),
      "inputSchema" => schema,
      "annotations" => Map.put(tool.annotations(), "title", tool.title())
    }
  end

  @doc "Raises a `ToolError` the model reads."
  def error!(message), do: raise(ToolError, message: message)

  @doc """
  The ticket with this reference (ESC-1042) or id, if the agent may see it. A
  ticket that does not exist and one the agent may not see get the same
  answer, so a call cannot tell them apart.
  """
  def find_ticket!(reference, user) do
    reference = reference |> String.trim() |> String.trim_leading("#")

    ticket =
      if reference != "" do
        TicketService.find(reference) ||
          if String.upcase(reference) != reference,
            do: TicketService.find(String.upcase(reference))
      end

    case ticket do
      %Ticket{} = ticket ->
        if Escalated.TicketVisibility.can_view?(ticket, user),
          do: ticket,
          else: not_found!(reference)

      _ ->
        not_found!(reference)
    end
  end

  defp not_found!(reference),
    do: error!("Ticket #{reference} was not found, or you do not have access to it.")

  @doc """
  Validates `arguments` against `rules`. Returns `{:ok, validated}` (only the
  listed fields that were given, cast) or `{:error, [message]}`.
  """
  def validate(arguments, rules) do
    {values, errors} =
      Enum.reduce(rules, {%{}, []}, fn {field, type, opts}, {values, errors} ->
        case check(Map.fetch(arguments, field), field, type, opts) do
          :skip -> {values, errors}
          {:ok, value} -> {Map.put(values, field, value), errors}
          {:error, message} -> {values, [message | errors]}
        end
      end)

    if errors == [], do: {:ok, values}, else: {:error, Enum.reverse(errors)}
  end

  defp check(:error, field, _type, opts) do
    if opts[:required], do: {:error, "The #{label(field)} field is required."}, else: :skip
  end

  defp check({:ok, nil}, field, type, opts), do: check(:error, field, type, opts)

  defp check({:ok, value}, field, :string, opts) when is_binary(value) do
    length = String.length(value)

    cond do
      opts[:required] && String.trim(value) == "" ->
        {:error, "The #{label(field)} field is required."}

      opts[:min] && length < opts[:min] ->
        {:error, "The #{label(field)} field must be at least #{opts[:min]} characters."}

      opts[:max] && length > opts[:max] ->
        {:error, "The #{label(field)} field must not be greater than #{opts[:max]} characters."}

      opts[:in] && value not in opts[:in] ->
        {:error, "The selected #{label(field)} is invalid."}

      true ->
        {:ok, value}
    end
  end

  defp check({:ok, _value}, field, :string, _opts),
    do: {:error, "The #{label(field)} field must be a string."}

  defp check({:ok, value}, field, :boolean, _opts) do
    case Escalated.Mcp.Settings.boolean(value, :invalid) do
      :invalid -> {:error, "The #{label(field)} field must be true or false."}
      boolean -> {:ok, boolean}
    end
  end

  defp check({:ok, value}, field, :integer, opts) do
    case integer(value) do
      nil ->
        {:error, "The #{label(field)} field must be an integer."}

      int ->
        cond do
          opts[:min] && int < opts[:min] ->
            {:error, "The #{label(field)} field must be at least #{opts[:min]}."}

          opts[:max] && int > opts[:max] ->
            {:error, "The #{label(field)} field must not be greater than #{opts[:max]}."}

          true ->
            {:ok, int}
        end
    end
  end

  defp integer(value) when is_integer(value), do: value
  defp integer(value) when is_float(value) and trunc(value) == value, do: trunc(value)

  defp integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp integer(_value), do: nil

  defp label(field), do: String.replace(field, "_", " ")
end
