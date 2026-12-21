defmodule SixnetAccountsWeb.PolicyController do
  @moduledoc """
  View, validate, save, and clear an organisation's Tailscale-style HuJSON
  access policy.

  Any member may view or validate; only an owner may save or clear.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Policies

  def show(conn, %{"slug" => slug}) do
    case Policies.get(account(conn), slug) do
      {:ok, org, role, policy} ->
        render_page(conn, org, role, %{
          draft: policy["policy"] || "",
          etag: policy["etag"],
          revision: policy["revision"] || 0,
          diagnostics: [],
          warnings: [],
          link_token: nil
        })

      {:error, :org_not_ready} ->
        conn
        |> put_flash(:error, "This organisation's network is not ready yet.")
        |> redirect(to: ~p"/orgs/#{slug}")

      {:error, :not_found} ->
        not_found(conn)

      {:error, _other} ->
        conn
        |> put_flash(:error, "Could not load the policy right now. Please try again.")
        |> redirect(to: ~p"/orgs/#{slug}")
    end
  end

  def validate(conn, %{"slug" => slug} = params) do
    draft = params["policy"] || ""
    etag = params["etag"] || ""

    with {:ok, org, role} <- member(conn, slug) do
      case Policies.validate(account(conn), slug, draft) do
        {:ok, _org, result} ->
          conn
          |> put_flash(
            :info,
            "Valid policy (#{result["tests_passed"]} tests passed, #{result["compiled_rules"]} rules)."
          )
          |> render_page(org, role, %{
            draft: draft,
            etag: etag,
            revision: nil,
            diagnostics: [],
            warnings: result["warnings"] || [],
            link_token: nil
          })

        {:error, {:invalid_policy, diagnostics}} ->
          conn
          |> put_status(422)
          |> render_page(org, role, %{
            draft: draft,
            etag: etag,
            revision: nil,
            diagnostics: diagnostics,
            warnings: [],
            link_token: nil
          })

        {:error, reason} ->
          conn
          |> put_flash(:error, problem(reason))
          |> redirect(to: ~p"/orgs/#{slug}/policy")
      end
    end
  end

  def save(conn, %{"slug" => slug} = params) do
    draft = params["policy"] || ""
    etag = params["etag"]

    with {:ok, org, role} <- member(conn, slug) do
      case Policies.set(account(conn), slug, draft, if_match: etag) do
        {:ok, _org, saved} ->
          warnings = saved["warnings"] || []
          suffix = if warnings == [], do: "", else: " (#{length(warnings)} warning(s))"

          conn
          |> put_flash(
            :info,
            "Policy saved (revision #{saved["revision"]}, #{saved["tests_passed"]} tests passed)#{suffix}."
          )
          |> redirect(to: ~p"/orgs/#{slug}/policy")

        {:error, {:invalid_policy, diagnostics}} ->
          conn
          |> put_status(422)
          |> render_page(org, role, %{
            draft: draft,
            etag: etag || "",
            revision: nil,
            diagnostics: diagnostics,
            warnings: [],
            link_token: nil
          })

        {:error, :etag_mismatch} ->
          conn
          |> put_status(409)
          |> put_flash(
            :error,
            "Someone else updated this policy. Reload to see the latest version."
          )
          |> render_page(org, role, %{
            draft: draft,
            etag: etag || "",
            revision: nil,
            diagnostics: [],
            warnings: [],
            link_token: nil
          })

        {:error, reason} ->
          conn
          |> put_flash(:error, problem(reason))
          |> redirect(to: ~p"/orgs/#{slug}/policy")
      end
    end
  end

  def clear(conn, %{"slug" => slug} = params) do
    with {:ok, _org, _role} <- member(conn, slug) do
      case Policies.clear(account(conn), slug, if_match: params["etag"]) do
        {:ok, _org, _cleared} ->
          conn
          |> put_flash(:info, "Policy cleared (reverted to default-deny).")
          |> redirect(to: ~p"/orgs/#{slug}/policy")

        {:error, reason} ->
          conn
          |> put_flash(:error, problem(reason))
          |> redirect(to: ~p"/orgs/#{slug}/policy")
      end
    end
  end

  def offer_link(conn, %{"slug" => slug} = params) do
    with {:ok, org, role} <- member(conn, slug) do
      case Policies.offer_link(account(conn), slug, params["consumer_slug"]) do
        {:ok, _org, %{"token" => token}} ->
          policy =
            case Policies.get(account(conn), slug) do
              {:ok, _o, _r, p} -> p
              _ -> %{"policy" => "", "etag" => "", "revision" => 0}
            end

          conn
          |> put_flash(
            :info,
            "Link offer created. Share this one-time token with an owner of the other organisation."
          )
          |> render_page(org, role, %{
            draft: policy["policy"] || "",
            etag: policy["etag"],
            revision: policy["revision"] || 0,
            diagnostics: [],
            warnings: [],
            link_token: token
          })

        {:error, reason} ->
          conn
          |> put_flash(:error, problem(reason))
          |> redirect(to: ~p"/orgs/#{slug}/policy")
      end
    end
  end

  def accept_link(conn, %{"slug" => slug} = params) do
    with {:ok, _org, _role} <- member(conn, slug) do
      case Policies.accept_link(account(conn), slug, params["token"]) do
        {:ok, _org, _link} ->
          conn
          |> put_flash(:info, "Cross-organisation link accepted.")
          |> redirect(to: ~p"/orgs/#{slug}/policy")

        {:error, reason} ->
          conn
          |> put_flash(:error, problem(reason))
          |> redirect(to: ~p"/orgs/#{slug}/policy")
      end
    end
  end

  def revoke_link(conn, %{"slug" => slug, "link_id" => link_id}) do
    with {:ok, _org, _role} <- member(conn, slug) do
      case Policies.revoke_link(account(conn), slug, link_id) do
        {:ok, _org, _link} ->
          conn
          |> put_flash(:info, "Cross-organisation link revoked.")
          |> redirect(to: ~p"/orgs/#{slug}/policy")

        {:error, reason} ->
          conn
          |> put_flash(:error, problem(reason))
          |> redirect(to: ~p"/orgs/#{slug}/policy")
      end
    end
  end

  def set_node_tags(conn, %{"slug" => slug, "node_id" => node_id} = params) do
    with {:ok, _org, _role} <- member(conn, slug) do
      case parse_tags(params["tags"]) do
        {:ok, tags} ->
          case Policies.set_node_tags(account(conn), slug, node_id, tags) do
            {:ok, _org, %{"tags" => []}} ->
              conn
              |> put_flash(:info, "Device tags cleared.")
              |> redirect(to: ~p"/orgs/#{slug}/policy")

            {:ok, _org, %{"tags" => updated}} when is_list(updated) ->
              conn
              |> put_flash(:info, "Device tags updated (#{Enum.join(updated, ", ")}).")
              |> redirect(to: ~p"/orgs/#{slug}/policy")

            {:ok, _org, _other} ->
              conn
              |> put_flash(:info, "Device tags updated.")
              |> redirect(to: ~p"/orgs/#{slug}/policy")

            {:error, reason} ->
              conn
              |> put_flash(:error, problem(reason))
              |> redirect(to: ~p"/orgs/#{slug}/policy")
          end

        :error ->
          conn
          |> put_flash(:error, problem(:invalid_tag))
          |> redirect(to: ~p"/orgs/#{slug}/policy")
      end
    end
  end

  defp parse_tags(raw) when is_binary(raw) do
    {:ok,
     raw
     |> String.split(~r/[\s,]+/, trim: true)
     |> Enum.uniq()}
  end

  defp parse_tags(_other), do: :error

  defp render_page(conn, org, role, state) do
    links =
      case Policies.list_links(account(conn), org.slug) do
        {:ok, _org, body} -> body
        _ -> %{"outgoing" => [], "incoming" => []}
      end

    tags_by_node =
      case Policies.node_tags(account(conn), org.slug) do
        {:ok, tags} -> tags
        _ -> %{}
      end

    devices =
      Enum.map(Orgs.devices(org), fn device ->
        Map.put(device, :tags, Map.get(tags_by_node, device.node_id, []))
      end)

    render(conn, :show,
      title: "Access policy · #{org.name}",
      org: org,
      role: role,
      draft: state.draft,
      etag: state.etag,
      revision: state.revision,
      diagnostics: state.diagnostics,
      warnings: state.warnings,
      link_token: state.link_token,
      links: links,
      members: Policies.members(org),
      devices: devices
    )
  end

  defp member(conn, slug) do
    case Orgs.for_member(account(conn), slug) do
      {:ok, org, role} -> {:ok, org, role}
      {:error, :not_found} -> not_found(conn)
    end
  end

  defp not_found(conn) do
    conn
    |> put_status(404)
    |> put_view(SixnetAccountsWeb.ErrorHTML)
    |> put_root_layout(false)
    |> render("404.html")
  end

  defp problem(:forbidden), do: "Only an organisation owner can change the access policy."
  defp problem(:etag_mismatch), do: "Someone else updated this policy. Reload and try again."
  defp problem(:org_not_ready), do: "This organisation's network is not ready yet."
  defp problem(:self_link), do: "An organisation cannot link to itself."
  defp problem(:already_linked), do: "A link between these organisations is already open."

  defp problem(:invalid_tag),
    do: "Invalid tag format. Tags must start with tag: (for example tag:db)."

  defp problem(:tag_not_allowed),
    do: "One or more tags are not allowed by this organisation's tagOwners policy."

  defp problem(:not_found), do: "That organisation, device, or link token was not found."
  defp problem(_other), do: "Could not update the policy right now. Please try again."

  defp account(conn), do: conn.assigns.session.account
end
