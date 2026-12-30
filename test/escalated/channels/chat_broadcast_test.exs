defmodule Escalated.Channels.ChatBroadcastTest do
  @moduledoc """
  Live chat events have to reach the topics `Escalated.Channels.ChatChannel`
  subscribes to: `"escalated:chat:<ticket_id>"` for one session and
  `"escalated:chat:queue"` for the agents' waiting list.

  `ChatSessionService` published every chat event through
  `Broadcasting.broadcast_ticket_event/2`, which only knows the ticket topics.
  A guest or agent joined to a chat channel heard nothing: no messages, no
  agent joining, no session ending.
  """
  use Escalated.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Escalated.Schemas.{AgentProfile, ChatRoutingRule, ChatSession, Department}
  alias Escalated.Services.ChatSessionService
  alias Escalated.Test.GuestAccessHelpers

  @pubsub Escalated.Test.ChatBroadcastPubSub

  setup do
    start_supervised!({Phoenix.PubSub, name: @pubsub})
    Application.put_env(:escalated, :broadcasting_enabled, true)
    Application.put_env(:escalated, :pubsub_server, @pubsub)

    on_exit(fn ->
      Application.delete_env(:escalated, :broadcasting_enabled)
      Application.delete_env(:escalated, :pubsub_server)
    end)

    :ok
  end

  defp start_chat! do
    {:ok, ticket, session} =
      ChatSessionService.start_session(%{guest_name: "Visitor", message: "Hi there"})

    {ticket, session}
  end

  defp subscribe(topic), do: :ok = Phoenix.PubSub.subscribe(@pubsub, topic)

  test "a chat message reaches the session's chat topic" do
    {ticket, session} = start_chat!()
    subscribe("escalated:chat:#{ticket.id}")
    # Control: the ticket topic already carried chat events, which proves
    # broadcasting is switched on for this test and the chat topic is the gap.
    subscribe("escalated:ticket:#{ticket.id}")

    {:ok, _reply} = ChatSessionService.send_message(session, "Can you help?")

    assert_receive %{event: "chat:message", payload: %{body: "Can you help?"}}
    assert_receive %{event: "chat:message", payload: %{body: "Can you help?"}}
  end

  test "of two agents taking the same waiting chat, one gets it" do
    {ticket, session} = start_chat!()

    assert {:ok, %{status: "active", agent_id: 900}} =
             ChatSessionService.assign_agent(session, 900)

    assert {:error, :not_waiting} = ChatSessionService.assign_agent(session, 901)
    assert ChatSessionService.find_by_ticket(ticket.id).agent_id == 900
    assert Escalated.repo().get!(Escalated.Schemas.Ticket, ticket.id).assigned_to == 900
  end

  test "a chat that is no longer waiting cannot be accepted" do
    {ticket, session} = start_chat!()
    {:ok, active} = ChatSessionService.assign_agent(session, 900)
    assert {:error, :not_waiting} = ChatSessionService.assign_agent(active, 901)

    {:ok, ended} = ChatSessionService.end_session(active)
    assert {:error, :not_waiting} = ChatSessionService.assign_agent(ended, 901)
    assert %{status: "ended", agent_id: 900} = ChatSessionService.find_by_ticket(ticket.id)
  end

  test "a ticket reassigned while its chat is accepted goes to the accepting agent" do
    {ticket, session} = start_chat!()
    repo = Escalated.repo()
    test_pid = self()
    tickets = from(t in Escalated.Schemas.Ticket, where: t.id == ^ticket.id)
    repo.update_all(tickets, set: [assigned_to: 900])

    # Someone else assigns the ticket just as the chat is claimed.
    :telemetry.attach(
      "reassign-meanwhile",
      repo.config()[:telemetry_prefix] ++ [:query],
      fn _event, _measurements, %{query: query}, _config ->
        if self() == test_pid and query =~ ~r/^UPDATE .*chat_sessions/ do
          :telemetry.detach("reassign-meanwhile")
          repo.update_all(tickets, set: [assigned_to: 901])
          send(test_pid, :reassigned)
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("reassign-meanwhile") end)

    assert {:ok, %{agent_id: 900}} = ChatSessionService.assign_agent(session, 900)
    assert_received :reassigned
    assert repo.get!(Escalated.Schemas.Ticket, ticket.id).assigned_to == 900
  end

  test "a chat stays in the queue when its ticket cannot be assigned" do
    {ticket, session} = start_chat!()
    repo = Escalated.repo()

    # An empty subject makes the ticket's own validation refuse the update.
    from(t in Escalated.Schemas.Ticket, where: t.id == ^ticket.id)
    |> repo.update_all(set: [subject: ""])

    assert {:error, %Ecto.Changeset{}} = ChatSessionService.assign_agent(session, 900)
    assert %{status: "waiting", agent_id: nil} = ChatSessionService.find_by_ticket(ticket.id)
  end

  # Routes chats to `routed_to`, and has 901 accept the chat when `event` is announced,
  # which is just before routing.
  defp accept_on!(event, routed_to \\ 900) do
    repo = Escalated.repo()

    for id <- [900, 901] do
      repo.insert!(%AgentProfile{user_id: id, chat_status: "online"})
    end

    rule = %{name: "Chat", agent_ids: [routed_to]}
    repo.insert!(ChatRoutingRule.changeset(%ChatRoutingRule{}, rule))

    hook = %{url: "https://example.test/hook", events: [event], active: true}
    {:ok, _} = Escalated.Webhooks.create(repo, hook)

    Application.put_env(:escalated, :webhook_sync, true)

    Application.put_env(:escalated, :webhook_http_client, fn _url, _headers, _body ->
      session = repo.one!(ChatSession)
      {:ok, _} = ChatSessionService.assign_agent(session, 901)
      {:ok, %{status: 200, body: "ok"}}
    end)

    on_exit(fn ->
      Application.delete_env(:escalated, :webhook_sync)
      Application.delete_env(:escalated, :webhook_http_client)
    end)
  end

  test "a transferred chat accepted while it is being routed answers with that agent" do
    {_ticket, session} = start_chat!()
    {:ok, active} = ChatSessionService.assign_agent(session, 900)
    department = Escalated.repo().insert!(%Department{name: "Billing", slug: "billing"})
    accept_on!("chat.transferred")

    assert {:ok, %{status: "active", agent_id: 901}} =
             ChatSessionService.transfer_session(active, to_department_id: department.id)
  end

  test "a transferred chat accepted while routing finds nobody answers with that agent" do
    {_ticket, session} = start_chat!()
    {:ok, active} = ChatSessionService.assign_agent(session, 900)
    department = Escalated.repo().insert!(%Department{name: "Billing", slug: "billing"})
    # 902 has no profile, so is not online.
    accept_on!("chat.transferred", 902)

    assert {:ok, %{status: "active", agent_id: 901}} =
             ChatSessionService.transfer_session(active, to_department_id: department.id)
  end

  test "a guest chat accepted while it is being routed answers with that agent" do
    accept_on!("chat.started")
    GuestAccessHelpers.configure()
    proof = GuestAccessHelpers.proof("visitor@example.test", "chat")
    guest = %{guest_email: "visitor@example.test", message: "Hello"}

    assert {:ok, _, %{status: "active", agent_id: 901}, _} =
             ChatSessionService.start_guest(proof, guest)
  end

  test "a guest is not sent the ids of staff" do
    {ticket, session} = start_chat!()
    topic = "escalated:chat:#{ticket.id}"

    Application.put_env(:escalated, :agent_check, fn _ -> true end)
    on_exit(fn -> Application.delete_env(:escalated, :agent_check) end)

    socket = %Phoenix.Socket{
      assigns: %{current_user: %{id: 1}},
      topic: topic,
      joined: true,
      transport_pid: self(),
      serializer: Phoenix.ChannelTest.NoopSerializer
    }

    event = %{event: "chat:agent_joined", payload: %{session_id: session.id, agent_id: 900}}

    {:noreply, _} = Escalated.Channels.ChatChannel.handle_info(event, socket)
    assert_receive %Phoenix.Socket.Message{payload: %{agent_id: 900}}

    GuestAccessHelpers.configure()
    proof = GuestAccessHelpers.proof("visitor@example.test", "chat")
    guest = %{guest_email: "visitor@example.test", message: "Hello"}
    {:ok, guest_ticket, _, access} = ChatSessionService.start_guest(proof, guest)
    grant = access["guest_access_token"]
    socket = %{socket | topic: "escalated:chat:#{guest_ticket.id}"}
    guest = %{current_user: nil, escalated_guest_grant: grant}
    {:noreply, _} = Escalated.Channels.ChatChannel.handle_info(event, %{socket | assigns: guest})
    assert_receive %Phoenix.Socket.Message{payload: %{agent_id: nil, session_id: _}}
  end

  test "a new session reaches the agents' queue topic" do
    subscribe("escalated:chat:queue")

    {ticket, _session} = start_chat!()

    ticket_id = ticket.id
    assert_receive %{event: "chat:session_started", payload: %{ticket_id: ^ticket_id}}
  end

  test "an agent joining and the session ending reach the session and the queue" do
    {ticket, session} = start_chat!()
    subscribe("escalated:chat:#{ticket.id}")
    subscribe("escalated:chat:queue")

    {:ok, active} = ChatSessionService.assign_agent(session, 900)
    {:ok, _ended} = ChatSessionService.end_session(active, causer_id: 900)

    for event <- ["chat:agent_joined", "chat:session_ended"] do
      # Once on the session topic, once on the queue.
      assert_receive %{event: ^event}
      assert_receive %{event: ^event}
    end
  end
end
