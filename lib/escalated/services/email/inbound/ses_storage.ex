defmodule Escalated.Services.Email.Inbound.SESStorage do
  @moduledoc false

  @limit 40 * 1024 * 1024
  @timeout 30_000
  @empty_hash :crypto.hash(:sha256, "") |> Base.encode16(case: :lower)

  # Only the authenticated relay may supply notifications. Never derive the
  # endpoint from the remote bucket name or follow redirects with credentials.
  def read(%{"type" => "S3", "bucketName" => bucket} = action) when is_binary(bucket) do
    if bucket != "" and bucket == System.get_env("ESCALATED_SES_S3_BUCKET") do
      fetch(bucket, action["objectKey"])
    else
      {:ok, nil}
    end
  end

  def read(_), do: {:ok, nil}

  defp fetch(bucket, key) do
    region = option("REGION", "ESCALATED_SES_REGION") || "us-east-1"
    id = option("KEY", "AWS_ACCESS_KEY_ID")
    secret = option("SECRET", "AWS_SECRET_ACCESS_KEY")
    token = option("SESSION_TOKEN", "AWS_SESSION_TOKEN")

    if valid?(bucket, key, region) and is_binary(id) and is_binary(secret) do
      {host, path} = location(bucket, key, region)
      now = Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ")
      headers = sign(host, path, region, now, id, secret, token)
      request = Finch.build(:get, "https://" <> host <> path, headers)
      request_fn = Escalated.config(:ses_s3_stream, &Finch.stream_while/5)
      opts = [request_timeout: @timeout, receive_timeout: @timeout, pool_timeout: @timeout]

      case request_fn.(request, Escalated.Ai.Finch, {nil, nil, 0, []}, &collect/2, opts) do
        {:ok, {200, size, count, chunks}} when count > 0 and (size == nil or size == count) ->
          {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

        _ ->
          {:error, :ses_storage}
      end
    else
      {:error, :ses_storage}
    end
  rescue
    _error in [RuntimeError, ArgumentError] -> {:error, :ses_storage}
  end

  defp option(name, fallback) do
    Enum.find_value(["ESCALATED_SES_S3_" <> name, fallback], fn key ->
      case System.get_env(key) do
        value when value in [nil, ""] -> nil
        value -> value
      end
    end)
  end

  defp valid?(bucket, key, region) do
    is_binary(key) and key != "" and Regex.match?(~r/\A[a-z0-9][a-z0-9.-]*[a-z0-9]\z/, bucket) and
      Regex.match?(~r/\A[a-z0-9-]+\z/, region) and
      not Enum.any?(String.split(key, "/"), &(&1 in [".", ".."]))
  end

  defp location(bucket, key, region) do
    host = "s3.#{region}.amazonaws.com"
    encoded = URI.encode(key, &(&1 == ?/ or URI.char_unreserved?(&1)))

    if String.contains?(bucket, ".") do
      {host, "/#{bucket}/#{encoded}"}
    else
      {"#{bucket}.#{host}", "/" <> encoded}
    end
  end

  defp collect({:status, 200}, _), do: {:cont, {200, nil, 0, []}}
  defp collect({:status, _}, _), do: {:halt, :invalid}

  defp collect({:headers, headers}, {200, _, count, chunks}) do
    value = Enum.find_value(headers, fn {name, v} -> if name == "content-length", do: v end)
    size = if value, do: String.to_integer(value)

    if size != nil and size > @limit,
      do: {:halt, :invalid},
      else: {:cont, {200, size, count, chunks}}
  end

  defp collect({:data, chunk}, {200, size, count, chunks}) do
    bytes = count + byte_size(chunk)
    if bytes > @limit, do: {:halt, :invalid}, else: {:cont, {200, size, bytes, [chunk | chunks]}}
  end

  defp collect(_, acc), do: {:cont, acc}

  @doc false
  def sign(host, path, region, now, id, secret, token) do
    parts = [binary_part(now, 0, 8), region, "s3", "aws4_request"]
    scope = Enum.join(parts, "/")
    headers = [{"x-amz-content-sha256", @empty_hash}, {"x-amz-date", now}]
    headers = if token, do: headers ++ [{"x-amz-security-token", token}], else: headers
    signed = [{"host", host} | headers]
    names = Enum.map_join(signed, ";", &elem(&1, 0))
    lines = Enum.map_join(signed, fn {name, value} -> "#{name}:#{value}\n" end)
    canonical = Enum.join(["GET", path, "", lines, names, @empty_hash], "\n")
    digest = :crypto.hash(:sha256, canonical) |> Base.encode16(case: :lower)
    input = Enum.join(["AWS4-HMAC-SHA256", now, scope, digest], "\n")
    key = Enum.reduce(parts, "AWS4" <> secret, &:crypto.mac(:hmac, :sha256, &2, &1))
    signature = :crypto.mac(:hmac, :sha256, key, input) |> Base.encode16(case: :lower)

    auth =
      "AWS4-HMAC-SHA256 Credential=#{id}/#{scope},SignedHeaders=#{names},Signature=#{signature}"

    [{"authorization", auth} | headers]
  end
end
