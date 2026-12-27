defmodule SixnetAccounts.Control.Verdict do
  @moduledoc """
  What to do about an answer from the control API.

  This is the delivery table of the design, as one function without side
  effects. It goes by the error's name as well as its status, because a status
  alone does not say who answered: a proxy's 404 must not be read as "already
  gone".
  """

  alias SixnetAccounts.Control.Answer

  @typedoc """
  The step that was sent:

    * `:network` - makes or renames a network;
    * `:person` - makes a person or changes their label;
    * `:removal` - takes a member, a person, a node or a service away;
    * `:closure` - closes a network, or looks in one for what to remove;
    * `:lookup` - reads what a removal would take away, to name it exactly;
    * `:share` - declares or approves a service on a device;
    * `:other` - anything else, such as adding a member.
  """
  @type role :: :network | :person | :removal | :closure | :lookup | :share | :other

  @typedoc """
  What we know ourselves:

    * `account_active` - whether the account it names is active. True when it
      names none;
    * `org_closed` - whether the organisation is closed here;
    * `known` - for a removal, whether the control API has told us that what it
      removes was there;
    * `lost_answer` - whether an earlier try of this command may have taken
      effect without our hearing of it;
    * `reconciling` - whether an operator's reconciliation wrote it.
  """
  @type facts :: %{
          account_active: boolean(),
          org_closed: boolean(),
          known: boolean(),
          lost_answer: boolean(),
          reconciling: boolean()
        }

  @type t ::
          :done
          | :already_gone
          | :retry
          | {:wait, reason :: String.t()}
          | :new_slug
          | :cancel
          | :refuse
          | {:stop, reason :: String.t()}
          | {:pause, reason :: String.t()}

  @share_refusals ~w(node_not_active port_taken kind_not_allowed service_removed)

  @doc """
  The verdict. `confirm` says whether a success is about the record that was
  named.
  """
  @spec decide(role(), {:ok, Answer.t()} | {:error, :no_answer}, (map() -> boolean()), facts()) ::
          t()
  def decide(_role, {:error, :no_answer}, _confirm, _facts), do: :retry

  def decide(role, {:ok, %Answer{status: status} = answer}, confirm, facts)
      when status in 200..299 do
    cond do
      answer.body == nil or not confirm.(answer.body) -> {:pause, "an answer was not recognised"}
      # The person was removed there, and cannot be brought back.
      role == :person and answer.body["removed_at"] != nil -> not_found(role, facts)
      true -> :done
    end
  end

  def decide(role, {:ok, %Answer{} = answer}, _confirm, facts), do: refused(role, answer, facts)

  # The control API limits only callers without a valid credential, so a 429
  # says the same as a 401.
  defp refused(_role, %{status: status}, _facts) when status in [401, 429],
    do: {:pause, "the credential was refused (#{status})"}

  defp refused(_role, %{status: 409, error: "idempotency_key_in_use"}, _facts), do: :retry

  defp refused(_role, %{status: 409, error: "network_limit"}, _facts),
    do: {:wait, "network_limit"}

  defp refused(_role, %{status: status, error: "prefix_space_exhausted"}, _facts)
       when status in [409, 503],
       do: {:wait, "prefix_space_exhausted"}

  defp refused(_role, %{status: status}, _facts) when status >= 500, do: :retry

  defp refused(role, %{status: 404, error: "not_found"}, facts), do: not_found(role, facts)
  defp refused(_role, %{status: 404}, _facts), do: {:pause, "an answer was not recognised"}

  defp refused(:network, %{status: 409, body: %{"fields" => %{"slug" => _taken}}}, _facts),
    do: :new_slug

  defp refused(_role, %{status: 409, error: "network_closed"}, %{org_closed: true}), do: :cancel

  defp refused(:share, %{status: status, error: error}, _facts)
       when status in [409, 422] and error in @share_refusals,
       do: :refuse

  # Every other refusal is a mistake on our side, and the same call would be
  # refused again. `no_gateway` is here too: only an enrolment may be told it.
  defp refused(_role, %{status: status, error: error}, _facts),
    do: {:stop, "#{status} #{error || "unnamed"}"}

  # Gone already, unless we were told that it was there and know that we have
  # not removed it since.
  defp not_found(:removal, %{known: true, lost_answer: false, reconciling: false}),
    do: {:pause, "something we know of was not found"}

  defp not_found(:removal, _facts), do: :already_gone
  # What was to be removed is not there to read, so there is nothing to remove.
  defp not_found(:lookup, _facts), do: :already_gone
  # The device has no address there yet.
  defp not_found(:share, _facts), do: :refuse
  # After a restore, a network that is not there is as good as closed.
  defp not_found(:closure, %{reconciling: true}), do: :already_gone

  defp not_found(_role, %{account_active: true}),
    do: {:pause, "something we know of was not found"}

  # Nothing was added for somebody who is leaving, which is what is wanted.
  defp not_found(_role, _facts), do: :refuse
end
