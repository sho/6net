defmodule Sixnet.ActorHelpers do
  @moduledoc "What a test reads off an actor: the network it acts in and the person it is."

  alias Sixnet.Actor
  alias Sixnet.Overlay.Network
  alias Sixnet.Repo
  alias Sixnet.Subjects

  @doc "The network the actor is acting in."
  def network_of(%Actor{network_id: id}), do: Repo.get!(Network, id)

  @doc "The person the actor is, as a subject."
  def person_of(%Actor{kind: "user", id: id}), do: Subjects.get(id)

  @doc "The same actor, acting in another network."
  def in_network(%Actor{} = actor, %Network{id: id}), do: %{actor | network_id: id}

  @doc "A person acting in a network, with what the client says they may do there."
  def actor_for(%Subjects.Subject{kind: "user"} = user, %Network{id: id}, role \\ :manage) do
    Actor.new("user", id: user.id, display: user.label, network_id: id, role: role)
  end
end
