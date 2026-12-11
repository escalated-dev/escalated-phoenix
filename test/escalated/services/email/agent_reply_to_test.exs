defmodule Escalated.Services.Email.AgentReplyToTest do
  use ExUnit.Case, async: true

  alias Escalated.Services.Email.MessageIdUtil

  defp mac(data, secret) do
    :crypto.mac(:hmac, :sha256, secret, data)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  test "builds an agent Reply-To bound to the ticket and the user" do
    address = MessageIdUtil.build_agent_reply_to(42, 7, "secret", "support.example.com")

    assert address == "reply+42.a7.#{mac("42|7|agent", "secret")}@support.example.com"
    assert MessageIdUtil.verify_agent_reply_to(address, "secret") == {42, "7"}
    assert MessageIdUtil.agent_reply_to?(address)
  end

  for {name, user_id} <- [
        uuid: "9b2f3c1e-2d4a-4b8e-9f00-1a2b3c4d5e6f",
        ulid: "01HZX3M4N5P6Q7R8S9T0VWXYZA"
      ] do
    test "accepts a #{name} user id and keeps its spelling" do
      address = MessageIdUtil.build_agent_reply_to(5, unquote(user_id), "secret", "d.test")
      assert MessageIdUtil.verify_agent_reply_to(address, "secret") == {5, unquote(user_id)}
    end
  end

  test "refuses a user id that cannot be written into an address" do
    assert MessageIdUtil.build_agent_reply_to(5, "a.b@c", "secret", "d.test") == nil

    assert MessageIdUtil.build_agent_reply_to(5, String.duplicate("a", 65), "secret", "d.test") ==
             nil
  end

  test "rejects a tampered or re-pointed agent Reply-To" do
    address = MessageIdUtil.build_agent_reply_to(42, 7, "secret", "d.test")
    [local, _] = String.split(address, "@")
    mac = String.slice(local, -16, 16)

    assert MessageIdUtil.verify_agent_reply_to("reply+42.a8.#{mac}@d.test", "secret") == nil
    assert MessageIdUtil.verify_agent_reply_to("reply+43.a7.#{mac}@d.test", "secret") == nil

    assert MessageIdUtil.verify_agent_reply_to("reply+42.a7.0000000000000000@d.test", "secret") ==
             nil

    assert MessageIdUtil.verify_agent_reply_to(address, "other-secret") == nil
    assert MessageIdUtil.verify_agent_reply_to(address, "") == nil
    # Shortened MACs are not accepted.
    short = "reply+42.a7.#{String.slice(mac, 0, 8)}@d.test"
    assert MessageIdUtil.verify_agent_reply_to(short, "secret") == nil
    refute MessageIdUtil.agent_reply_to?(short)
  end

  test "accepts an upper-cased MAC, as some servers change case" do
    address = MessageIdUtil.build_agent_reply_to(42, 7, "secret", "d.test")
    assert MessageIdUtil.verify_agent_reply_to(String.upcase(address), "secret") == {42, "7"}
  end

  test "keeps the requester format and the agent format apart" do
    requester = MessageIdUtil.build_reply_to(42, "secret", "d.test")
    agent = MessageIdUtil.build_agent_reply_to(42, 7, "secret", "d.test")

    refute MessageIdUtil.agent_reply_to?(requester)
    assert MessageIdUtil.verify_agent_reply_to(requester, "secret") == nil
    assert MessageIdUtil.verify_reply_to(agent, "secret") == nil
    assert MessageIdUtil.verify_reply_to(requester, "secret") == 42
  end
end
