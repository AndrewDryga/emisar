defmodule EmisarWeb.SSOControllerTest do
  @moduledoc """
  The OIDC relying-party login endpoints. The `oidcc` protocol layer is stubbed
  (`StubOIDC`, exactly as `Emisar.SSOTest` does it) so these exercise the real
  begin/stash + callback/login plumbing with canned claims and no live IdP.
  """
  use EmisarWeb.ConnCase, async: true
  import ExUnit.CaptureLog
  alias Emisar.{Accounts, Auth, Crypto, Fixtures, Repo}
  alias Emisar.SSO.{IdentityProvider, UserIdentity}
  alias EmisarWeb.OIDCIdentityHandoff

  # The session key the controller stashes the OIDC transaction secrets under.
  @stash_key "sso_login"
  @member_mfa_reset_stash_key "member_mfa_reset_sso"
  @identity_link_stash_key "sso_identity_link"
  @code_link ~r"/sign_in/magic/([^/]+)/([0-9A-Z]{6})"

  # A ceremony a form POST starts reaches the IdP through the nonce'd handoff
  # page. A 302 there is refused by browsers that apply `form-action 'self'`
  # to the redirect after a form submission, so no Location may be sent, and
  # form-action must stay exactly 'self'.
  defp assert_provider_handoff(conn) do
    body = html_response(conn, 200)
    assert body =~ ~s(data-authorize-url="https://idp.test/auth")
    assert body =~ "window.location.replace(target)"
    assert get_resp_header(conn, "location") == []
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "; form-action 'self'; "
    assert [nonce] = Regex.run(~r/'nonce-([^']+)'/, csp, capture: :all_but_first)
    assert body =~ ~s(<script nonce="#{nonce}">)
    conn
  end

  defmodule StubOIDC do
    @behaviour Emisar.SSO.OIDC

    @impl Emisar.SSO.OIDC
    def begin_authorization(_provider, _opts) do
      {:ok, %{authorize_url: "https://idp.test/auth", state: "s", nonce: "n", pkce_verifier: "v"}}
    end

    # The test supplies the validated claims via `params["_claims"]`.
    @impl Emisar.SSO.OIDC
    def verify_callback(_provider, params, _stashed) do
      claims = params["_claims"] || %{}
      claims = normalize_numeric_auth_time(claims)
      {:ok, %{identifier: claims["sub"], claims: claims}}
    end

    # ConnTest query-encodes the canned claims, while a real decoded ID token
    # preserves JSON numbers. Restore that one protocol type so the stub models
    # oidcc's verified claim map instead of Plug's query-string representation.
    defp normalize_numeric_auth_time(%{"auth_time" => auth_time} = claims)
         when is_binary(auth_time) do
      case Integer.parse(auth_time) do
        {value, ""} -> Map.put(claims, "auth_time", value)
        _other -> claims
      end
    end

    defp normalize_numeric_auth_time(claims), do: claims
  end

  # OIDC secrets at their real lengths: a 43-character state and nonce and a
  # 128-character PKCE verifier, the RFC 7636 maximum.
  defmodule RealLengthOIDC do
    @behaviour Emisar.SSO.OIDC

    @impl Emisar.SSO.OIDC
    def begin_authorization(_provider, _opts) do
      {:ok,
       %{
         authorize_url: "https://idp.test/auth",
         state: String.duplicate("s", 43),
         nonce: String.duplicate("n", 43),
         pkce_verifier: String.duplicate("v", 128)
       }}
    end

    @impl Emisar.SSO.OIDC
    defdelegate verify_callback(provider, params, stashed), to: StubOIDC
  end

  # A stub whose callback failure has no tailored operator copy — the log still
  # classifies the transport boundary without exposing the dependency value.
  defmodule FailingOIDC do
    @behaviour Emisar.SSO.OIDC

    @impl Emisar.SSO.OIDC
    def begin_authorization(_provider, _opts) do
      {:ok, %{authorize_url: "https://idp.test/auth", state: "s", nonce: "n", pkce_verifier: "v"}}
    end

    @impl Emisar.SSO.OIDC
    def verify_callback(_provider, _params, _stashed), do: {:error, :token_endpoint_unreachable}
  end

  # The token endpoint answered 200 with no `id_token` — an OAuth2-only endpoint,
  # or an app registration that dropped the `openid` scope. oidcc calls that a
  # success and leaves the field as `:none`, which the seam turns into this
  # shaped error instead of raising on `:none.claims()`.
  defmodule NoIdTokenOIDC do
    @behaviour Emisar.SSO.OIDC

    @impl Emisar.SSO.OIDC
    def begin_authorization(_provider, _opts) do
      {:ok, %{authorize_url: "https://idp.test/auth", state: "s", nonce: "n", pkce_verifier: "v"}}
    end

    @impl Emisar.SSO.OIDC
    def verify_callback(_provider, _params, _stashed), do: {:error, :missing_id_token}
  end

  defmodule RateLimitedCallbackOIDC do
    @behaviour Emisar.SSO.OIDC

    @impl Emisar.SSO.OIDC
    def begin_authorization(_provider, _opts), do: {:error, :not_used}

    @impl Emisar.SSO.OIDC
    def verify_callback(_provider, _params, _stashed), do: {:error, :rate_limited}
  end

  # Another Member took the callback's address between its contact match and
  # its insert. That takes two transactions, which `Emisar.SSOPolicyConcurrencyTest`
  # runs on real connections; this seam hands the controller the same refusal.
  defmodule MemberEmailTakenOIDC do
    @behaviour Emisar.SSO.OIDC

    @impl Emisar.SSO.OIDC
    def begin_authorization(_provider, _opts), do: {:error, :not_used}

    @impl Emisar.SSO.OIDC
    def verify_callback(_provider, _params, _stashed), do: {:error, :member_email_taken}
  end

  # A stub whose BEGIN step fails — a misconfigured provider whose discovery
  # document can't be fetched. Drives the `begin/2` controller's `with` else.
  defmodule FailingBeginOIDC do
    @behaviour Emisar.SSO.OIDC

    @impl Emisar.SSO.OIDC
    def begin_authorization(_provider, _opts), do: {:error, :discovery_failed}

    @impl Emisar.SSO.OIDC
    def verify_callback(_provider, _params, _stashed), do: {:error, :unreachable}
  end

  defmodule SensitiveBeginOIDC do
    @behaviour Emisar.SSO.OIDC

    @impl Emisar.SSO.OIDC
    def begin_authorization(_provider, _opts) do
      send(self(), :sensitive_begin_oidc_called)

      {:error,
       {:failed_connect,
        [
          {:to_address, {{203, 0, 113, 10}, 443}},
          {:inet,
           [
             cacerts: ["TLS_CA_SENTINEL"],
             client_secret: "CLIENT_SECRET_SENTINEL"
           ], {:tls_alert, "RAW_IDP_BODY_SENTINEL"}}
        ]}}
    end

    @impl Emisar.SSO.OIDC
    def verify_callback(_provider, _params, _stashed), do: {:error, :unreachable}
  end

  defmodule SensitiveCallbackOIDC do
    @behaviour Emisar.SSO.OIDC

    @impl Emisar.SSO.OIDC
    def begin_authorization(_provider, _opts) do
      {:ok, %{authorize_url: "https://idp.test/auth", state: "s", nonce: "n", pkce_verifier: "v"}}
    end

    @impl Emisar.SSO.OIDC
    def verify_callback(_provider, _params, _stashed) do
      send(self(), :sensitive_callback_oidc_called)

      {:error,
       {:http_error, 401,
        %{
          "id_token" => "ID_TOKEN_SENTINEL",
          "access_token" => "ACCESS_TOKEN_SENTINEL",
          "refresh_token" => "REFRESH_TOKEN_SENTINEL",
          "claims" => %{"email" => "CLAIMS_SENTINEL"},
          "client_secret" => "CLIENT_SECRET_SENTINEL",
          "body" => "RAW_IDP_BODY_SENTINEL",
          "tls" => ["TLS_CA_SENTINEL"]
        }}}
    end
  end

  defmodule SensitiveFallbackOIDC do
    @behaviour Emisar.SSO.OIDC

    @impl Emisar.SSO.OIDC
    def begin_authorization(_provider, _opts), do: {:error, :not_used}

    @impl Emisar.SSO.OIDC
    def verify_callback(_provider, _params, _stashed) do
      send(self(), :sensitive_fallback_oidc_called)

      {:error,
       {:unexpected_dependency_failure,
        %{
          id_token: "ID_TOKEN_SENTINEL",
          claims: %{"sub" => "CLAIMS_SENTINEL"},
          detail: "RAW_IDP_BODY_SENTINEL\nforged_event reason=ok FORGED_LOG_LINE_SENTINEL"
        }}}
    end
  end

  defmodule RecordingOIDC do
    @behaviour Emisar.SSO.OIDC

    @impl Emisar.SSO.OIDC
    def begin_authorization(provider, _opts) do
      send(self(), {:oidc_begin, provider.id})
      {:ok, %{authorize_url: "https://idp.test/auth", state: "s", nonce: "n", pkce_verifier: "v"}}
    end

    @impl Emisar.SSO.OIDC
    def verify_callback(provider, _params, _stashed) do
      send(self(), {:oidc_callback, provider.id})
      {:error, :token_endpoint_unreachable}
    end
  end

  defmodule UnsafeAuthorizeOIDC do
    @behaviour Emisar.SSO.OIDC

    @impl Emisar.SSO.OIDC
    def begin_authorization(_provider, _opts) do
      {:ok,
       %{
         authorize_url: "javascript:alert('unsafe')",
         state: "s",
         nonce: "n",
         pkce_verifier: "v"
       }}
    end

    @impl Emisar.SSO.OIDC
    def verify_callback(_provider, _params, _stashed), do: {:error, :not_used}
  end

  setup do
    Emisar.Config.put_override(:emisar, :sso_oidc_impl, StubOIDC)
    :ok
  end

  defp enterprise_account do
    Fixtures.Accounts.create_account(plan: "enterprise")
  end

  defp provider_fixture(account, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          kind: :okta,
          name: "Okta",
          issuer: "https://idp.test",
          client_id: "cid",
          client_secret: "secret",
          enabled: true,
          default_role: :viewer
        },
        Map.new(attrs)
      )

    {:ok, provider} = Repo.insert(IdentityProvider.Changeset.create(account.id, attrs))
    provider
  end

  defp stash_callback(conn, provider) do
    conn
    |> init_test_session(%{})
    |> put_session(@stash_key, %{
      provider_id: provider.id,
      state: "s",
      nonce: "n",
      pkce_verifier: "v",
      redirect_uri: "https://emisar.test/sign_in/sso/callback"
    })
  end

  defp conn_from(index) do
    build_conn()
    |> put_req_header("x-forwarded-for", "198.51.100.#{index}, 8.233.97.247")
  end

  describe "GET /sign_in/sso/:provider_id (begin)" do
    test "redirects to the IdP and stashes the login state", %{conn: conn} do
      provider = provider_fixture(enterprise_account())

      conn = get(conn, ~p"/sign_in/sso/#{provider.id}")

      assert redirected_to(conn) == "https://idp.test/auth"

      stash = get_session(conn, @stash_key)
      assert stash.provider_id == provider.id
      assert stash.state == "s"
      assert stash.nonce == "n"
      assert stash.pkce_verifier == "v"
    end

    test "a disabled provider flashes and redirects to /sign_in", %{conn: conn} do
      provider = provider_fixture(enterprise_account(), enabled: false)

      conn = get(conn, ~p"/sign_in/sso/#{provider.id}")

      assert redirected_to(conn) == ~p"/sign_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "no longer available"
      refute get_session(conn, @stash_key)
    end

    test "a provider on a disabled account cannot begin sign-in", %{conn: conn} do
      {_owner, account, subject} = Fixtures.Subjects.owner_subject(%{plan: "enterprise"})
      provider = provider_fixture(account)

      assert {:ok, _account} =
               Emisar.Accounts.set_account_disabled_for_support(
                 account.id,
                 true,
                 "Temporary hold",
                 subject
               )

      conn = get(conn, ~p"/sign_in/sso/#{provider.id}")

      assert redirected_to(conn) == ~p"/sign_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "no longer available"
      refute get_session(conn, @stash_key)
    end

    test "an unknown provider flashes and redirects to /sign_in", %{conn: conn} do
      conn = get(conn, ~p"/sign_in/sso/#{Ecto.UUID.generate()}")

      assert redirected_to(conn) == ~p"/sign_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "no longer available"
    end

    test "the stashed redirect_uri is the fixed registered callback, not an attacker-supplied one",
         %{conn: conn} do
      # `begin/2` always computes `redirect_uri` as
      # `url(~p"/sign_in/sso/callback")`; it is NOT read from the request. A query
      # param trying to inject a phishing callback is ignored — the stash (which the
      # callback later trusts) carries the fixed registered URI, so there is no
      # open-redirect / token-exfiltration surface at begin.
      provider = provider_fixture(enterprise_account())

      conn =
        get(conn, ~p"/sign_in/sso/#{provider.id}", %{"redirect_uri" => "https://evil.test/steal"})

      stash = get_session(conn, @stash_key)
      assert stash.redirect_uri == url(~p"/sign_in/sso/callback")
      refute stash.redirect_uri =~ "evil.test"
    end

    test "begin emits no sign-in audit — the user isn't authenticated yet", %{conn: conn} do
      # begin only redirects to the IdP and stashes the
      # transaction secrets; authentication happens at the callback. So no
      # `user.signed_in` (or other sign-in) audit row is written on the provider's
      # account at this step — attribution waits until an identity is actually proven.
      account = enterprise_account()
      provider = provider_fixture(account)

      _conn = get(conn, ~p"/sign_in/sso/#{provider.id}")

      signed_in =
        Emisar.Audit.Event.Query.all()
        |> Emisar.Audit.Event.Query.by_account_id(account.id)
        |> Emisar.Audit.Event.Query.by_event_type("user.signed_in")
        |> Repo.all()

      assert signed_in == []
    end

    test "a provider whose begin_auth fails (misconfig) gets the same generic error, no stash",
         %{conn: conn} do
      # the provider is real and enabled, but `begin_auth`
      # fails (e.g. its IdP discovery document is unreachable). The `with` else maps
      # ANY such failure to the one generic "no longer available" copy — never the
      # raw reason — redirects to /sign_in, and leaves no half-built login stash
      # behind. Same copy as an unknown provider: a misconfig isn't a different
      # signal an attacker can read.
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, FailingBeginOIDC)
      provider = provider_fixture(enterprise_account())

      conn = get(conn, ~p"/sign_in/sso/#{provider.id}")

      assert redirected_to(conn) == ~p"/sign_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "no longer available"
      refute get_session(conn, @stash_key)
    end

    test "begin logs one bounded reason without dependency secrets or TLS payloads", %{conn: conn} do
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, SensitiveBeginOIDC)
      provider = provider_fixture(enterprise_account())

      log =
        capture_log(fn ->
          failed = get(conn, ~p"/sign_in/sso/#{provider.id}")
          assert redirected_to(failed) == ~p"/sign_in"
        end)

      assert log =~ "sso_begin_failed reason=idp_unreachable"
      assert_receive :sensitive_begin_oidc_called
      refute_sensitive_log(log)
    end

    test "one IP cannot rotate unknown provider ids past the public work cap" do
      Emisar.Config.put_override(:emisar, :rate_limit_enabled, true)

      for _attempt <- 1..20 do
        response = get(conn_from(201), ~p"/sign_in/sso/#{Ecto.UUID.generate()}")
        assert redirected_to(response) == ~p"/sign_in"
      end

      rejected = get(conn_from(201), ~p"/sign_in/sso/#{Ecto.UUID.generate()}")
      assert html_response(rejected, 429) =~ "Try again in 1 minute."
      assert get_resp_header(rejected, "retry-after") == ["60"]

      allowed = get(conn_from(202), ~p"/sign_in/sso/#{Ecto.UUID.generate()}")
      assert redirected_to(allowed) == ~p"/sign_in"
    end

    test "provider work uses the canonical id across UUID casing and leaves another provider free" do
      Emisar.Config.put_override(:emisar, :rate_limit_enabled, true)
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, RecordingOIDC)
      provider = provider_fixture(enterprise_account())
      provider_id = provider.id

      for attempt <- 1..60 do
        path_id = if rem(attempt, 2) == 0, do: String.upcase(provider_id), else: provider_id
        response = get(conn_from(attempt), "/sign_in/sso/#{path_id}")
        assert redirected_to(response) == "https://idp.test/auth"
        assert_receive {:oidc_begin, ^provider_id}
      end

      rejected = get(conn_from(61), ~p"/sign_in/sso/#{provider_id}")
      assert html_response(rejected, 429) =~ "Try again in 1 minute."
      assert get_resp_header(rejected, "retry-after") == ["60"]
      refute_receive {:oidc_begin, ^provider_id}

      other = provider_fixture(enterprise_account())
      other_id = other.id
      allowed = get(conn_from(62), ~p"/sign_in/sso/#{other.id}")
      assert redirected_to(allowed) == "https://idp.test/auth"
      assert_receive {:oidc_begin, ^other_id}
    end

    test "a cross-site navigation starts nothing and leaves this browser's ceremonies alone" do
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, RecordingOIDC)
      provider = provider_fixture(enterprise_account())
      provider_id = provider.id

      conn =
        build_conn()
        |> init_test_session(%{
          "member_mfa_reset_sso" => %{state: "in-flight"},
          "magic_link_token_id" => "pending-code"
        })
        |> put_req_header("sec-fetch-site", "cross-site")

      landed = get(conn, ~p"/sign_in/sso/#{provider_id}")

      assert redirected_to(landed) == ~p"/app/#{provider.account_id}/sign_in"
      assert get_session(landed, "member_mfa_reset_sso") == %{state: "in-flight"}
      assert get_session(landed, "magic_link_token_id") == "pending-code"
      refute get_session(landed, :sso_login)
      refute_received {:oidc_begin, ^provider_id}

      same_origin = build_conn() |> put_req_header("sec-fetch-site", "same-origin")
      started = get(same_origin, ~p"/sign_in/sso/#{provider_id}")
      assert redirected_to(started) == "https://idp.test/auth"
      assert_received {:oidc_begin, ^provider_id}
    end

    test "one client address cannot use up a provider's sign-ins" do
      Emisar.Config.put_override(:emisar, :rate_limit_enabled, true)
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, RecordingOIDC)
      provider = provider_fixture(enterprise_account())
      provider_id = provider.id

      for _attempt <- 1..20 do
        response = get(conn_from(231), ~p"/sign_in/sso/#{provider_id}")
        assert redirected_to(response) == "https://idp.test/auth"
        assert_receive {:oidc_begin, ^provider_id}
      end

      assert get(conn_from(231), ~p"/sign_in/sso/#{provider_id}").status == 429

      allowed = get(conn_from(232), ~p"/sign_in/sso/#{provider_id}")
      assert redirected_to(allowed) == "https://idp.test/auth"
      assert_receive {:oidc_begin, ^provider_id}
    end
  end

  describe "POST /app/:account/settings/team/:membership/reset_mfa/sso" do
    test "an authenticated SSO owner begins a dedicated reset reauthentication", %{conn: conn} do
      reset = member_mfa_reset_controller_fixture(conn)

      conn =
        post(
          reset.conn,
          ~p"/app/#{reset.account}/settings/team/#{reset.target.id}/reset_mfa/sso"
        )

      assert_provider_handoff(conn)

      stash = get_session(conn, @member_mfa_reset_stash_key)
      assert stash.actor_membership_id == reset.actor.id
      assert stash.account_id == reset.account.id
      assert stash.identity_id == reset.identity.id
      assert stash.provider_identifier == reset.identity.provider_identifier
      assert stash.target_membership_id == reset.target.id
      assert stash.target_mfa_enabled_at == reset.target.mfa_enabled_at
      assert stash.target_updated_at == reset.target.updated_at
      assert is_integer(stash.started_at)
      refute get_session(conn, @stash_key)

      assert {:ok, %{membership_id: actor_id}} =
               Emisar.Auth.fetch_session_by_token(reset.session_token, reset.account.id)

      assert actor_id == reset.actor.id
    end

    test "GET is not routed and POST requires the browser CSRF token", %{conn: conn} do
      reset = member_mfa_reset_controller_fixture(conn)

      path =
        ~p"/app/#{reset.account}/settings/team/#{reset.target.id}/reset_mfa/sso"

      assert get(reset.conn, path).status == 404

      show_conn = get(reset.conn, ~p"/app/#{reset.account}/settings/team")

      [csrf_token] =
        show_conn.resp_body
        |> LazyHTML.from_document()
        |> LazyHTML.query("meta[name='csrf-token']")
        |> LazyHTML.attribute("content")

      assert_error_sent(403, fn ->
        reset.conn
        |> Plug.Conn.put_private(:plug_skip_csrf_protection, false)
        |> post(path, %{})
      end)

      allowed =
        show_conn
        |> recycle()
        |> Plug.Conn.put_private(:plug_skip_csrf_protection, false)
        |> post(path, %{"_csrf_token" => csrf_token})

      assert_provider_handoff(allowed)
    end

    test "the callback resets the target without replacing or re-minting the actor session", %{
      conn: conn
    } do
      reset = member_mfa_reset_controller_fixture(conn)

      begun =
        post(
          reset.conn,
          ~p"/app/#{reset.account}/settings/team/#{reset.target.id}/reset_mfa/sso"
        )

      before_tokens = actor_token_count(reset)

      completed =
        begun
        |> recycle()
        |> get(~p"/sign_in/sso/callback", %{
          "_claims" => %{
            "sub" => reset.identity.provider_identifier,
            "auth_time" => System.system_time(:second)
          }
        })

      assert redirected_to(completed) == ~p"/app/#{reset.account}/settings/team"
      refute get_session(completed, @member_mfa_reset_stash_key)
      assert session_token(completed, reset.account) == reset.session_token
      assert is_nil(Repo.reload!(reset.target).mfa_enabled_at)

      assert {:ok, %{membership_id: actor_id} = actor_session} =
               Emisar.Auth.fetch_session_by_token(reset.session_token, reset.account.id)

      assert actor_id == reset.actor.id
      assert actor_session.auth_method == :sso
      assert actor_session.user_identity_id == reset.identity.id
      assert actor_token_count(reset) == before_tokens

      refute Emisar.Audit.Event.Query.all()
             |> Emisar.Audit.Event.Query.by_event_type("user.signed_in")
             |> Repo.exists?()
    end

    test "a wrong subject or revoked provider trust has no provisioning or reset side effects", %{
      conn: conn
    } do
      for revoke_trust? <- [false, true] do
        reset = member_mfa_reset_controller_fixture(conn)

        begun =
          post(
            reset.conn,
            ~p"/app/#{reset.account}/settings/team/#{reset.target.id}/reset_mfa/sso"
          )

        if revoke_trust? do
          reset.provider
          |> Ecto.Changeset.change(satisfies_mfa: false)
          |> Repo.update!()
        end

        members_before = Repo.aggregate(Emisar.Accounts.Membership, :count)
        identities_before = Repo.aggregate(Emisar.SSO.UserIdentity, :count)
        links_before = Repo.aggregate(Emisar.SSO.LinkRequest, :count)

        subject = if revoke_trust?, do: reset.identity.provider_identifier, else: "wrong-subject"

        completed =
          begun
          |> recycle()
          |> get(~p"/sign_in/sso/callback", %{
            "_claims" => %{
              "sub" => subject,
              "auth_time" => System.system_time(:second)
            }
          })

        assert redirected_to(completed) == ~p"/app/#{reset.account.id}/settings/team"
        assert Phoenix.Flash.get(completed.assigns.flash, :error) =~ "reauthentication failed"
        refute is_nil(Repo.reload!(reset.target).mfa_enabled_at)
        assert Repo.aggregate(Emisar.Accounts.Membership, :count) == members_before
        assert Repo.aggregate(Emisar.SSO.UserIdentity, :count) == identities_before
        assert Repo.aggregate(Emisar.SSO.LinkRequest, :count) == links_before

        assert {:ok, _actor_session} =
                 Emisar.Auth.fetch_session_by_token(reset.session_token, reset.account.id)
      end
    end

    test "a target re-enrollment during the IdP round trip is not reset", %{conn: conn} do
      reset = member_mfa_reset_controller_fixture(conn)

      begun =
        post(
          reset.conn,
          ~p"/app/#{reset.account}/settings/team/#{reset.target.id}/reset_mfa/sso"
        )

      new_epoch = DateTime.add(reset.target.mfa_enabled_at, 1, :second)

      re_enrolled =
        Fixtures.Memberships.set_mfa_state(reset.target,
          mfa_secret: Emisar.Auth.generate_mfa_secret(),
          mfa_enabled_at: new_epoch,
          mfa_recovery_codes: ["new-recovery-digest"]
        )

      target_session = Fixtures.Auth.create_session_token!(re_enrolled, :magic_link, nil)

      completed =
        begun
        |> recycle()
        |> get(~p"/sign_in/sso/callback", %{
          "_claims" => %{
            "sub" => reset.identity.provider_identifier,
            "auth_time" => System.system_time(:second)
          }
        })

      assert redirected_to(completed) == ~p"/app/#{reset.account.id}/settings/team"
      assert Repo.reload!(reset.target).mfa_enabled_at == new_epoch

      assert {:ok, _session} =
               Emisar.Auth.fetch_session_by_token(target_session, reset.account.id)
    end

    test "an SSO-only admin resets through a fresh IdP reauthentication", %{conn: conn} do
      account = enterprise_account()
      provider = provider_fixture(account, satisfies_mfa: true)

      admin =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "admin",
          email_verified?: false
        )

      identity =
        Fixtures.SSO.create_user_identity(
          account_id: account.id,
          provider_id: provider.id,
          membership: admin
        )

      conn = log_in_member(conn, admin, auth_method: :sso, user_identity_id: identity.id)
      token = session_token(conn, account)
      target = enrolled_target(account)

      begun = post(conn, ~p"/app/#{account}/settings/team/#{target.id}/reset_mfa/sso")
      assert_provider_handoff(begun)

      completed =
        begun
        |> recycle()
        |> get(~p"/sign_in/sso/callback", %{
          "_claims" => %{
            "sub" => identity.provider_identifier,
            "auth_time" => System.system_time(:second)
          }
        })

      assert redirected_to(completed) == ~p"/app/#{account}/settings/team"
      assert Phoenix.Flash.get(completed.assigns.flash, :info) =~ "MFA reset."
      assert is_nil(Repo.reload!(target).mfa_enabled_at)
      assert session_token(completed, account) == token
    end

    test "a revoked actor session takes the controlled failure path", %{conn: conn} do
      reset = member_mfa_reset_controller_fixture(conn)

      begun =
        post(
          reset.conn,
          ~p"/app/#{reset.account}/settings/team/#{reset.target.id}/reset_mfa/sso"
        )

      :ok = Fixtures.Auth.delete_session_token!(reset.session_token)

      completed =
        begun
        |> recycle()
        |> get(~p"/sign_in/sso/callback", %{
          "_claims" => %{
            "sub" => reset.identity.provider_identifier,
            "auth_time" => System.system_time(:second)
          }
        })

      assert redirected_to(completed) == ~p"/app/#{reset.account.id}/settings/team"
      refute get_session(completed, @member_mfa_reset_stash_key)
      assert Phoenix.Flash.get(completed.assigns.flash, :error) =~ "reauthentication failed"
      refute is_nil(Repo.reload!(reset.target).mfa_enabled_at)
    end
  end

  describe "POST /app/:account/settings/sso/identity/link (connection verification)" do
    test "starts the signed verification ceremony and binds its session stash", %{conn: conn} do
      link = identity_link_controller_fixture(conn)

      begun =
        post(link.conn, ~p"/app/#{link.account}/settings/sso/identity/link", %{
          "handoff" => link.handoff
        })

      body = html_response(begun, 200)
      assert body =~ ~s(data-authorize-url="https://idp.test/auth")
      assert body =~ "window.location.replace(target)"
      assert get_resp_header(begun, "location") == []
      assert get_resp_header(begun, "cache-control") == ["no-store"]

      assert [csp] = get_resp_header(begun, "content-security-policy")
      assert csp =~ "form-action 'self'"
      assert [nonce] = Regex.run(~r/'nonce-([^']+)'/, csp, capture: :all_but_first)
      assert body =~ ~s(<script nonce="#{nonce}">)

      stash = get_session(begun, @identity_link_stash_key)
      assert stash.actor_membership_id == link.membership.id
      assert stash.actor_session_token_digest == link.session_digest
      assert stash.account_id == link.account.id
      assert stash.provider_id == link.provider.id
      assert is_integer(stash.started_at)
      refute Map.has_key?(stash, :purpose)
      refute get_session(begun, @stash_key)
      refute get_session(begun, @member_mfa_reset_stash_key)
      assert session_token(begun, link.account) == link.session_token
    end

    test "an unsafe authorization URL returns to the connection without a stash", %{conn: conn} do
      link = identity_link_controller_fixture(conn)
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, UnsafeAuthorizeOIDC)

      failed =
        post(link.conn, ~p"/app/#{link.account}/settings/sso/identity/link", %{
          "handoff" => link.handoff
        })

      assert redirected_to(failed) == ~p"/app/#{link.account}/settings/sso/#{link.provider.id}"
      assert Phoenix.Flash.get(failed.assigns.flash, :error) =~ "Couldn't start provider sign-in"
      refute get_session(failed, @identity_link_stash_key)
      assert session_token(failed, link.account) == link.session_token
    end

    test "startup failures return to the connection for enabled and disabled providers", %{
      conn: conn
    } do
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, FailingBeginOIDC)

      for enabled <- [true, false] do
        link = identity_link_controller_fixture(conn, enabled: enabled)

        failed =
          post(link.conn, ~p"/app/#{link.account}/settings/sso/identity/link", %{
            "handoff" => link.handoff,
            "return_to" => "https://attacker.test/"
          })

        assert redirected_to(failed) ==
                 ~p"/app/#{link.account}/settings/sso/#{link.provider.id}"

        assert Phoenix.Flash.get(failed.assigns.flash, :error) =~
                 "Couldn't start provider sign-in"

        refute get_session(failed, @identity_link_stash_key)
        assert session_token(failed, link.account) == link.session_token
        assert Repo.reload!(link.provider).enabled == enabled
        assert is_nil(Repo.reload!(link.provider).sign_in_verified_at)
      end
    end

    test "still rechecks management permission before provider work", %{conn: conn} do
      link = identity_link_controller_fixture(conn)
      Fixtures.Memberships.force_role(link.membership, "viewer")
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, RecordingOIDC)

      failed =
        post(link.conn, ~p"/app/#{link.account}/settings/sso/identity/link", %{
          "handoff" => link.handoff
        })

      assert redirected_to(failed) == ~p"/app/#{link.account}/settings/sso/#{link.provider.id}"
      refute get_session(failed, @identity_link_stash_key)
      refute_receive {:oidc_begin, _provider_id}
    end

    test "callback failures also return to the connection", %{conn: conn} do
      link = identity_link_controller_fixture(conn, enabled: false)
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, FailingOIDC)

      begun =
        post(link.conn, ~p"/app/#{link.account}/settings/sso/identity/link", %{
          "handoff" => link.handoff
        })

      failed =
        begun |> recycle() |> get(~p"/sign_in/sso/callback", %{"state" => "s", "code" => "code"})

      assert redirected_to(failed) ==
               ~p"/app/#{link.account.id}/settings/sso/#{link.provider.id}"

      refute get_session(failed, @identity_link_stash_key)
      assert session_token(failed, link.account) == link.session_token
      refute Repo.reload!(link.provider).enabled
      assert is_nil(Repo.reload!(link.provider).sign_in_verified_at)
    end

    test "the callback binds the identity and verifies a disabled connection without replacing the session",
         %{conn: conn} do
      link = identity_link_controller_fixture(conn, enabled: false)
      token_count = Auth.UserToken.Query.by_membership(link.account.id, link.membership.id)
      tokens_before = Repo.aggregate(token_count, :count)

      begun =
        post(link.conn, ~p"/app/#{link.account}/settings/sso/identity/link", %{
          "handoff" => link.handoff
        })

      completed =
        begun
        |> recycle()
        |> get(~p"/sign_in/sso/callback", %{
          "_claims" => %{
            "sub" => "workforce|verifying-admin",
            "email" => link.membership.email,
            "email_verified" => "true",
            "auth_time" => System.system_time(:second)
          }
        })

      assert redirected_to(completed) ==
               ~p"/app/#{link.account.id}/settings/sso/#{link.provider.id}"

      assert Phoenix.Flash.get(completed.assigns.flash, :info) =~ "sign-in verified"
      refute get_session(completed, @identity_link_stash_key)
      assert session_token(completed, link.account) == link.session_token

      assert {:ok, %Auth.UserToken{auth_method: :magic_link, user_identity_id: nil}} =
               Auth.fetch_session_by_token(link.session_token, link.account.id)

      assert Repo.aggregate(token_count, :count) == tokens_before

      identity =
        Emisar.SSO.UserIdentity.Query.not_deleted()
        |> Emisar.SSO.UserIdentity.Query.by_provider_id(link.provider.id)
        |> Emisar.SSO.UserIdentity.Query.by_membership_id(link.membership.id)
        |> Repo.one!()

      assert identity.provider_identifier == "workforce|verifying-admin"
      assert identity.created_by == :user

      reloaded = Repo.reload!(link.provider)
      assert reloaded.enabled == false
      assert %DateTime{} = reloaded.sign_in_verified_at
      assert reloaded.sign_in_verified_by_membership_id == link.membership.id
    end

    test "a copied handoff cannot cross workspaces or sessions", %{conn: conn} do
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, RecordingOIDC)
      link = identity_link_controller_fixture(conn)

      # The same browser also holds a session in another workspace.
      {elsewhere, _other_owner, other_account} =
        register_and_log_in(link.conn, %{account: %{plan: "enterprise"}})

      wrong_workspace =
        post(elsewhere, ~p"/app/#{other_account}/settings/sso/identity/link", %{
          "handoff" => link.handoff
        })

      assert redirected_to(wrong_workspace) == ~p"/app/#{other_account}/settings/sso"
      refute get_session(wrong_workspace, @identity_link_stash_key)

      # Another session of the same Member does not carry the digest it names.
      wrong_session =
        build_conn()
        |> log_in_member(link.membership)
        |> post(~p"/app/#{link.account}/settings/sso/identity/link", %{
          "handoff" => link.handoff
        })

      assert redirected_to(wrong_session) == ~p"/app/#{link.account}/settings/sso"
      refute get_session(wrong_session, @identity_link_stash_key)
      refute_receive {:oidc_begin, _provider_id}
    end

    test "an invalid handoff fails closed without beginning provider work", %{conn: conn} do
      link = identity_link_controller_fixture(conn)
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, RecordingOIDC)

      failed =
        post(link.conn, ~p"/app/#{link.account}/settings/sso/identity/link", %{
          "handoff" => "not-signed",
          "provider_id" => link.provider.id,
          "return_to" => "https://attacker.test/"
        })

      assert redirected_to(failed) == ~p"/app/#{link.account}/settings/sso"
      assert Phoenix.Flash.get(failed.assigns.flash, :error) =~ "Confirm your code"
      refute get_session(failed, @identity_link_stash_key)
      refute_receive {:oidc_begin, _provider_id}
    end
  end

  # An SSO-only workspace (require_sso, an enabled connection) and an
  # invitation whose emailed code this browser has just proved: the browser
  # holds the invitation's SSO proof and was sent to the workspace's sign-in.
  defp proved_sso_invitation(conn) do
    {_owner, account, subject} = Fixtures.Subjects.owner_subject(%{plan: "enterprise"})
    provider = provider_fixture(account)
    email = "invitee-#{System.unique_integer([:positive])}@acme.test"

    {:ok, %{membership: invitation, invitation_token: token}} =
      Accounts.invite_user_to_account(
        Fixtures.Accounts.invitation_attrs(email: email, role: "operator"),
        subject
      )

    Fixtures.Accounts.set_account_settings(account, %{require_sso: true})

    requested =
      post(conn, ~p"/accept_invitation/#{token}", %{
        "member" => %{"display_name" => "Invited Name"}
      })

    assert_received {:email, sent}
    [_, code_id, code] = Regex.run(@code_link, sent.text_body)
    proved = requested |> recycle() |> get(~p"/sign_in/magic/#{code_id}/#{code}")

    %{account: account, provider: provider, invitation: invitation, email: email, proved: proved}
  end

  defp invitee_callback(conn, fixture, sub \\ "okta|invitee") do
    get(conn, ~p"/sign_in/sso/callback", %{
      "_claims" => %{
        "sub" => sub,
        "email" => fixture.email,
        "email_verified" => "true",
        "auth_time" => System.system_time(:second)
      }
    })
  end

  defp exported_live_session(html) do
    [_, signed] = Regex.run(~r/data-phx-session="([^"]+)"/, html)
    salt = EmisarWeb.Endpoint.config(:live_view)[:signing_salt]

    {:ok, {_version, %{session: exported}}} =
      Phoenix.Token.verify(EmisarWeb.Endpoint, salt, signed)

    exported
  end

  describe "an invitation's continue-with-SSO step" do
    test "the code proves the inbox; the workspace's page continues at its IdP and the proof rides no URL or page",
         %{conn: conn} do
      fixture = proved_sso_invitation(conn)

      assert redirected_to(fixture.proved) == ~p"/app/#{fixture.account}/sign_in"
      proof = get_session(fixture.proved, :invitation_sso_proof)
      assert is_binary(proof)
      refute get_session(fixture.proved, :sessions)
      # Nothing is accepted by the code alone.
      assert is_nil(Repo.reload!(fixture.invitation).invitation_accepted_at)

      html =
        fixture.proved
        |> recycle()
        |> get(~p"/app/#{fixture.account}/sign_in")
        |> html_response(200)

      assert html =~ "Join #{fixture.account.name}"
      assert html =~ ~s(action="/sign_in/sso/invitation")
      assert html =~ ~s(value="#{fixture.provider.id}")
      refute html =~ ~s(action="/app/#{fixture.account.slug}/sign_in/email")
      refute html =~ proof
      exported = exported_live_session(html)
      refute Map.has_key?(exported, "invitation_sso_proof")
      refute inspect(exported) =~ proof
    end

    test "the IdP step accepts, binds the identity and signs the invitee in, in this browser", %{
      conn: conn
    } do
      fixture = proved_sso_invitation(conn)

      begun =
        fixture.proved
        |> recycle()
        |> post(~p"/sign_in/sso/invitation", %{"provider_id" => fixture.provider.id})

      assert_provider_handoff(begun)
      assert get_session(begun, "invitation_sso")
      refute get_session(begun, @stash_key)

      completed = begun |> recycle() |> invitee_callback(fixture)

      assert redirected_to(completed) == ~p"/app/#{fixture.account}"
      refute get_session(completed, :invitation_sso_proof)
      refute get_session(completed, "invitation_sso")

      assert {:ok, session} =
               Auth.fetch_session_by_token(
                 session_token(completed, fixture.account),
                 fixture.account.id
               )

      assert session.membership_id == fixture.invitation.id
      assert session.auth_method == :sso

      accepted = Repo.reload!(fixture.invitation)
      assert %DateTime{} = accepted.invitation_accepted_at
      assert accepted.display_name == "Invited Name"

      assert %UserIdentity{provider_identifier: "okta|invitee"} =
               UserIdentity.Query.not_deleted()
               |> UserIdentity.Query.by_provider_id(fixture.provider.id)
               |> UserIdentity.Query.by_membership_id(fixture.invitation.id)
               |> Repo.one()
    end

    test "a browser holding six sessions and a full return path finishes the step at the input limits",
         %{conn: conn} do
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, RealLengthOIDC)

      conn =
        Enum.reduce(1..6, conn, fn _n, conn ->
          {conn, _owner, _account} = register_and_log_in(conn)
          conn
        end)

      other = Fixtures.Accounts.create_account()
      prefix = "/app/#{other.slug}/runs?source="
      conn = get(conn, prefix <> String.duplicate("x", 1024 - byte_size(prefix)))
      assert byte_size(get_session(conn, :user_return_to)) == 1024

      Emisar.Config.put_override(:emisar, :mixpanel_enabled, true)
      Emisar.Config.put_override(:emisar, :analytics_test_pid, self())

      # A marketing link's campaign, captured by an ordinary browser GET, rides
      # the same cookie until the invitation's SSO handoff drops it.
      long = String.duplicate("c", 255)

      conn =
        conn
        |> recycle()
        |> put_req_header("user-agent", "Mozilla/5.0 (Macintosh) Chrome/126.0.0.0 Safari/537.36")
        |> get(
          "/docs/connect-multiple-accounts?" <>
            URI.encode_query(%{
              "utm_source" => "partner",
              "utm_campaign" => long,
              "utm_content" => long
            })
        )

      assert get_session(conn, :analytics_campaign_attribution)["utm_campaign"] == long
      assert byte_size(conn.resp_cookies["_emisar_web_key"].value) < 4096

      {_owner, account, subject} = Fixtures.Subjects.owner_subject(%{plan: "enterprise"})
      provider = provider_fixture(account)

      email =
        "invitee-#{System.unique_integer([:positive])}-#{String.duplicate("a", 200)}@acme.test"

      {:ok, %{invitation_token: token}} =
        Accounts.invite_user_to_account(
          Fixtures.Accounts.invitation_attrs(email: email, role: "operator"),
          subject
        )

      Fixtures.Accounts.set_account_settings(account, %{require_sso: true})

      requested =
        conn
        |> recycle()
        |> post(~p"/accept_invitation/#{token}", %{
          "member" => %{"display_name" => String.duplicate("語", 255)}
        })

      assert_received {:email, sent}
      [_, code_id, code] = Regex.run(@code_link, sent.text_body)
      proved = requested |> recycle() |> get(~p"/sign_in/magic/#{code_id}/#{code}")
      assert redirected_to(proved) == ~p"/app/#{account}/sign_in"
      refute get_session(proved, :analytics_campaign_attribution)
      refute get_session(proved, :marketing_entry)

      begun =
        proved
        |> recycle()
        |> post(~p"/sign_in/sso/invitation", %{"provider_id" => provider.id})

      assert_provider_handoff(begun)
      assert byte_size(begun.resp_cookies["_emisar_web_key"].value) < 4096

      completed = begun |> recycle() |> invitee_callback(%{email: email})
      assert redirected_to(completed) == ~p"/app/#{account}"
      assert length(get_session(completed, :sessions)) == 6
    end

    test "the step is offered only to the proof's browser and workspace", %{conn: conn} do
      fixture = proved_sso_invitation(conn)
      other_account = Fixtures.Accounts.create_account()

      # Another browser sees the workspace's ordinary SSO-only sign-in.
      elsewhere = build_conn() |> get(~p"/app/#{fixture.account}/sign_in") |> html_response(200)
      refute elsewhere =~ "Join #{fixture.account.name}"
      assert elsewhere =~ ~p"/sign_in/sso/#{fixture.provider.id}"

      # This browser, on another workspace's page, signs in there as usual.
      other_page =
        fixture.proved
        |> recycle()
        |> get(~p"/app/#{other_account}/sign_in")
        |> html_response(200)

      refute other_page =~ "Join"
      refute other_page =~ ~s(action="/sign_in/sso/invitation")

      # Without the proof there is nothing to begin.
      refused =
        post(build_conn(), ~p"/sign_in/sso/invitation", %{"provider_id" => fixture.provider.id})

      assert redirected_to(refused) == ~p"/sign_in"
      refute get_session(refused, "invitation_sso")
    end

    test "an IdP failure keeps the proof for a retry; a gone invitation drops it", %{conn: conn} do
      fixture = proved_sso_invitation(conn)
      browser = recycle(fixture.proved)
      begun = post(browser, ~p"/sign_in/sso/invitation", %{"provider_id" => fixture.provider.id})

      Emisar.Config.put_override(:emisar, :sso_oidc_impl, FailingOIDC)
      failed = begun |> recycle() |> invitee_callback(fixture)

      assert redirected_to(failed) == ~p"/app/#{fixture.account.id}/sign_in"
      assert get_session(failed, :invitation_sso_proof)
      refute get_session(failed, :sessions)
      assert is_nil(Repo.reload!(fixture.invitation).invitation_accepted_at)

      Emisar.Config.put_override(:emisar, :sso_oidc_impl, StubOIDC)

      retried =
        failed
        |> recycle()
        |> post(~p"/sign_in/sso/invitation", %{"provider_id" => fixture.provider.id})

      Fixtures.Memberships.mark_membership_as_deleted(fixture.invitation)
      gone = retried |> recycle() |> invitee_callback(fixture)

      assert redirected_to(gone) == ~p"/sign_in"
      assert Phoenix.Flash.get(gone.assigns.flash, :error) =~ "can no longer be accepted"
      refute get_session(gone, :invitation_sso_proof)
      refute get_session(gone, :sessions)
    end
  end

  describe "the callback's dispatch order" do
    defp ceremony_stashes(account, provider) do
      [
        {"invitation_sso", %{account_id: account.id, provider_id: provider.id, state: "s"}},
        {"mfa_enrollment_sso", %{account_id: account.id, provider_id: provider.id, state: "s"}},
        {@identity_link_stash_key, %{account_id: account.id, provider_id: provider.id}},
        {@member_mfa_reset_stash_key, %{account_id: account.id, target_membership_id: "x"}}
      ]
    end

    test "each authenticated ceremony owns an invalid callback; none falls through to sign-in or JIT",
         %{conn: conn} do
      account = enterprise_account()
      provider = provider_fixture(account)
      email = "jit-#{System.unique_integer([:positive])}@acme.test"
      claims = %{"sub" => "okta|jit-probe", "email" => email, "email_verified" => "true"}

      for {key, stash} <- ceremony_stashes(account, provider) do
        failed =
          conn
          |> stash_callback(provider)
          |> put_session(key, stash)
          |> get(~p"/sign_in/sso/callback", %{"_claims" => claims})

        refute get_session(failed, key), "#{key} was not consumed"
        assert get_session(failed, @stash_key), "#{key} let the callback reach sign-in"
        refute get_session(failed, :sessions)
        assert Accounts.peek_sync_membership_by_email(account.id, email) == nil
      end
    end

    test "the first stash present in order owns each callback", %{conn: conn} do
      account = enterprise_account()
      provider = provider_fixture(account)
      stashes = ceremony_stashes(account, provider)

      conn =
        Enum.reduce(stashes, stash_callback(conn, provider), fn {key, stash}, conn ->
          put_session(conn, key, stash)
        end)

      Enum.reduce(stashes, conn, fn {key, _stash}, browser ->
        after_callback = get(browser, ~p"/sign_in/sso/callback", %{"_claims" => %{"sub" => "x"}})
        refute get_session(after_callback, key)
        assert get_session(after_callback, @stash_key)
        recycle(after_callback)
      end)
    end
  end

  describe "POST /app/:account/mfa_setup/sso (MFA enrollment proof)" do
    defp sso_only_member(conn) do
      account = enterprise_account()
      provider = provider_fixture(account)

      member =
        Fixtures.Memberships.create_membership(
          account_id: account.id,
          role: "operator",
          email_verified?: false
        )

      identity =
        Fixtures.SSO.create_user_identity(provider_id: provider.id, membership: member)

      conn = log_in_member(conn, member, auth_method: :sso, user_identity_id: identity.id)
      %{account: account, provider: provider, member: member, identity: identity, conn: conn}
    end

    test "a fresh IdP sign-in as the same identity leaves an enrollment proof for the MFA page",
         %{conn: conn} do
      fixture = sso_only_member(conn)

      begun = post(fixture.conn, ~p"/app/#{fixture.account}/mfa_setup/sso")
      assert_provider_handoff(begun)
      assert get_session(begun, "mfa_enrollment_sso")

      completed =
        begun
        |> recycle()
        |> get(~p"/sign_in/sso/callback", %{
          "_claims" => %{
            "sub" => fixture.identity.provider_identifier,
            "auth_time" => System.system_time(:second)
          }
        })

      assert redirected_to(completed) == ~p"/app/#{fixture.account}/mfa_setup"
      assert is_binary(get_session(completed, :mfa_enrollment_proof))
      refute get_session(completed, "mfa_enrollment_sso")
      # The ceremony proves; it signs nothing new in.
      assert session_token(completed, fixture.account) ==
               session_token(fixture.conn, fixture.account)
    end

    test "another identity at the IdP yields no proof", %{conn: conn} do
      fixture = sso_only_member(conn)
      begun = post(fixture.conn, ~p"/app/#{fixture.account}/mfa_setup/sso")

      refused =
        begun
        |> recycle()
        |> get(~p"/sign_in/sso/callback", %{
          "_claims" => %{
            "sub" => "okta|somebody-else",
            "auth_time" => System.system_time(:second)
          }
        })

      assert redirected_to(refused) == ~p"/app/#{fixture.account.id}/mfa_setup"
      assert Phoenix.Flash.get(refused.assigns.flash, :error) =~ "couldn't confirm it was you"
      refute get_session(refused, :mfa_enrollment_proof)
    end

    test "an email-code session cannot start it: session age is never a proof", %{conn: conn} do
      fixture = sso_only_member(conn)
      verified = Fixtures.Memberships.create_membership(account_id: fixture.account.id)
      email_session = log_in_member(build_conn(), verified)

      refused = post(email_session, ~p"/app/#{fixture.account}/mfa_setup/sso")

      assert redirected_to(refused) == ~p"/app/#{fixture.account}/mfa_setup"
      assert Phoenix.Flash.get(refused.assigns.flash, :error) =~ "Couldn't start single sign-on"
      refute get_session(refused, "mfa_enrollment_sso")
    end
  end

  describe "GET /sign_in/sso/callback" do
    test "a saved callback cookie cannot replay provider work past the shared cap" do
      Emisar.Config.put_override(:emisar, :rate_limit_enabled, true)
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, RecordingOIDC)
      provider = provider_fixture(enterprise_account())
      provider_id = provider.id

      begun = get(conn_from(121), ~p"/sign_in/sso/#{provider.id}")
      assert_receive {:oidc_begin, ^provider_id}

      _log =
        capture_log(fn ->
          for attempt <- 122..180 do
            response =
              begun
              |> recycle()
              |> put_req_header("x-forwarded-for", "198.51.100.#{attempt}, 8.233.97.247")
              |> get(~p"/sign_in/sso/callback", %{"state" => "s", "code" => "code"})

            assert redirected_to(response) == ~p"/sign_in"
            assert_receive {:oidc_callback, ^provider_id}
          end

          rejected =
            begun
            |> recycle()
            |> put_req_header("x-forwarded-for", "198.51.100.181, 8.233.97.247")
            |> get(~p"/sign_in/sso/callback", %{"state" => "s", "code" => "code"})

          assert redirected_to(rejected) == ~p"/sign_in"
          refute_receive {:oidc_callback, ^provider_id}
        end)

      other = provider_fixture(enterprise_account())
      other_id = other.id
      allowed = get(conn_from(182), ~p"/sign_in/sso/#{other.id}")
      assert redirected_to(allowed) == "https://idp.test/auth"
      assert_receive {:oidc_begin, ^other_id}
    end

    test "the callback route is independently capped by client IP" do
      Emisar.Config.put_override(:emisar, :rate_limit_enabled, true)

      for _attempt <- 1..20 do
        response = get(conn_from(101), ~p"/sign_in/sso/callback")
        assert redirected_to(response) == ~p"/sign_in"
      end

      rejected = get(conn_from(101), ~p"/sign_in/sso/callback")
      assert rejected.status == 429

      allowed = get(conn_from(102), ~p"/sign_in/sso/callback")
      assert redirected_to(allowed) == ~p"/sign_in"
    end

    test "an SSO sign-in adds its workspace's session and keeps this browser's others", %{
      conn: conn
    } do
      {conn, _owner, signed_in_account} = register_and_log_in(conn)
      kept_token = session_token(conn, signed_in_account)
      account = enterprise_account()
      provider = provider_fixture(account)

      conn =
        conn
        |> put_session(@stash_key, %{
          provider_id: provider.id,
          state: "s",
          nonce: "n",
          pkce_verifier: "v",
          redirect_uri: "https://emisar.test/sign_in/sso/callback"
        })
        |> get(~p"/sign_in/sso/callback", %{
          "_claims" => %{
            "sub" => "okta|second-workspace",
            "email" => "second@acme.test",
            "email_verified" => "true"
          }
        })

      assert redirected_to(conn) == ~p"/app/#{account}"
      refute get_session(conn, @stash_key)

      assert conn |> get_session(:sessions) |> Enum.map(&elem(&1, 0)) == [
               signed_in_account.id,
               account.id
             ]

      assert session_token(conn, signed_in_account) == kept_token
      assert {:ok, _kept} = Auth.fetch_session_by_token(kept_token, signed_in_account.id)
    end

    test "SSO started after an abandoned email code stays within the session cookie", %{
      conn: conn
    } do
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, RealLengthOIDC)

      conn =
        Enum.reduce(1..6, conn, fn _n, conn ->
          {conn, _owner, _account} = register_and_log_in(conn)
          conn
        end)

      other = Fixtures.Accounts.create_account()
      prefix = "/app/#{other.slug}/runs?source="
      conn = get(conn, prefix <> String.duplicate("x", 1024 - byte_size(prefix)))

      # The whole attribution allowance plus the public landing context.
      Emisar.Config.put_override(:emisar, :mixpanel_enabled, true)
      Emisar.Config.put_override(:emisar, :analytics_test_pid, self())

      conn =
        conn
        |> recycle()
        |> put_req_header("user-agent", "Mozilla/5.0 (Macintosh) Chrome/126.0.0.0 Safari/537.36")
        |> get(
          "/docs/connect-multiple-accounts?" <>
            URI.encode_query(%{
              "utm_source" => "partner",
              "utm_campaign" => String.duplicate("c", 255),
              "utm_term" => String.duplicate("t", 220)
            })
        )

      assert get_session(conn, :marketing_entry) == {"/docs/connect-multiple-accounts", nil}
      attribution = get_session(conn, :analytics_campaign_attribution)

      assert Enum.sum(for {key, value} <- attribution, do: byte_size(key) + byte_size(value)) ==
               512

      # An email code asked for and left ("Start again"), then SSO instead.
      # The longest address the form accepts (254 bytes).
      address =
        String.duplicate("a", 64) <>
          "@" <> Enum.map_join([63, 63, 56], ".", &String.duplicate("b", &1)) <> ".test"

      asked =
        conn
        |> recycle()
        |> post(~p"/app/#{other}/sign_in/email", %{"user" => %{"email" => address}})

      assert get_session(asked, :magic_link_token_id)

      account = enterprise_account()
      provider = provider_fixture(account)
      begun = asked |> recycle() |> get(~p"/sign_in/sso/#{provider.id}")

      assert redirected_to(begun) == "https://idp.test/auth"
      assert byte_size(begun.resp_cookies["_emisar_web_key"].value) < 4096
      refute get_session(begun, :magic_link_token_id)
    end

    test "a Team choice survives the SSO sign-in it needed to resume the billing selector", %{
      conn: conn
    } do
      account = enterprise_account()
      provider = provider_fixture(account)
      intent = EmisarWeb.BillingIntent.sign("team", :year)

      conn =
        conn
        |> init_test_session(%{billing_intent: intent, user_return_to: ~p"/app/billing/start"})
        |> stash_callback(provider)
        |> get(~p"/sign_in/sso/callback", %{
          "_claims" => %{
            "sub" => "okta|billing-resume",
            "email" => "billing-resume@acme.test",
            "email_verified" => "true"
          }
        })

      assert redirected_to(conn) == ~p"/app/billing/start"
      assert get_session(conn, :billing_intent) == intent
    end

    test "a first sign-in creates an SSO-only Member and signs it in", %{conn: conn} do
      account = enterprise_account()
      provider = provider_fixture(account)
      # Claims ride the callback as query params, so the provider's boolean
      # email-verification claim arrives as the string "true".
      claims = %{
        "sub" => "okta|cb-1",
        "email" => "cb@acme.test",
        "email_verified" => "true"
      }

      conn =
        conn
        |> stash_callback(provider)
        |> get(~p"/sign_in/sso/callback", %{"_claims" => claims})

      # SSO lands on the workspace whose IdP this is (its slug), not bare /app.
      assert redirected_to(conn) == ~p"/app/#{account}"
      # …and the workspace is remembered for the sign-in picker (signed cookie).
      assert Map.has_key?(conn.resp_cookies, "emisar_recent_accounts")
      refute (Phoenix.Flash.get(conn.assigns.flash, :info) || "") =~ "Welcome to emisar"
      refute get_session(conn, @stash_key)

      token = session_token(conn, account)
      assert {:ok, auth} = Auth.fetch_session_by_token(token, account.id)
      assert auth.auth_method == :sso
      assert auth.user_identity_id

      member = Emisar.Accounts.peek_sync_membership_by_email(account.id, "cb@acme.test")
      assert member.id == auth.membership_id
      # An IdP's claim never proves the address for email sign-in.
      assert is_nil(member.email_verified_at)
    end

    test "a removed identity cannot sign into a replacement seat and explains recovery", %{
      conn: conn
    } do
      {_owner, account, subject} = Fixtures.Subjects.owner_subject(%{plan: "enterprise"})
      provider = provider_fixture(account)

      %{membership: member, identity: identity} = Fixtures.SSO.create_directory_member(provider)

      assert {:ok, _removed} = Emisar.Accounts.delete_membership(member, subject)

      replacement =
        Fixtures.Memberships.create_membership(account_id: account.id, email: member.email)

      conn =
        conn
        |> stash_callback(provider)
        |> get(~p"/sign_in/sso/callback", %{
          "_claims" => %{
            "sub" => identity.provider_identifier,
            "email" => member.email,
            "email_verified" => "true"
          }
        })

      assert redirected_to(conn) == ~p"/sign_in"

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~
               "accept the emailed invitation first"

      refute get_session(conn, :sessions)
      refute get_session(conn, @stash_key)
      assert Repo.reload!(identity).membership_id == member.id
      refute Repo.reload!(replacement).disabled_at
    end

    test "account disable between begin and callback prevents JIT side effects", %{conn: conn} do
      {_owner, account, subject} = Fixtures.Subjects.owner_subject(%{plan: "enterprise"})
      provider = provider_fixture(account)

      claims = %{
        "sub" => "okta|disabled",
        "email" => "disabled@acme.test",
        "email_verified" => "true"
      }

      conn = conn |> init_test_session(%{}) |> get(~p"/sign_in/sso/#{provider.id}")

      assert {:ok, _account} =
               Emisar.Accounts.set_account_disabled_for_support(
                 account.id,
                 true,
                 "Temporary hold",
                 subject
               )

      conn = conn |> recycle() |> get(~p"/sign_in/sso/callback", %{"_claims" => claims})

      refute get_session(conn, :sessions)
      assert redirected_to(conn) == ~p"/sign_in"

      assert is_nil(
               Emisar.Accounts.peek_sync_membership_by_email(account.id, "disabled@acme.test")
             )
    end

    test "a protected OAuth request resumes after SSO sign-in", %{conn: conn} do
      account = enterprise_account()
      provider = provider_fixture(account)

      claims = %{
        "sub" => "okta|oauth",
        "email" => "oauth@acme.test",
        "email_verified" => "true"
      }

      verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

      {:ok, client} =
        Emisar.OAuth.register_client(%{
          "client_name" => "Cloud LLM",
          "redirect_uris" => ["https://llm.example/oauth/callback"]
        })

      params = %{
        client_id: client.id,
        redirect_uri: "https://llm.example/oauth/callback",
        response_type: "code",
        code_challenge: challenge,
        code_challenge_method: "S256",
        scope: "mcp offline_access",
        state: "resume-sso",
        resource: EmisarWeb.Endpoint.url() <> "/api/mcp/rpc"
      }

      authorize_path = ~p"/oauth/authorize?#{params}"
      conn = get(conn, authorize_path)
      assert redirected_to(conn) == ~p"/sign_in"

      conn = conn |> recycle() |> get(~p"/sign_in/sso/#{provider.id}")

      conn =
        conn
        |> recycle()
        |> get(~p"/sign_in/sso/callback", %{"_claims" => claims})

      assert redirected_to(conn) == authorize_path

      html = conn |> recycle() |> get(authorize_path) |> html_response(200)
      assert html =~ "Authorize"
    end

    test "a successful callback records the user.signed_in audit with method sso", %{conn: conn} do
      account = enterprise_account()
      provider = provider_fixture(account)

      claims = %{
        "sub" => "okta|audit-1",
        "email" => "audit@acme.test",
        "email_verified" => "true"
      }

      conn =
        conn
        |> stash_callback(provider)
        |> get(~p"/sign_in/sso/callback", %{"_claims" => claims})

      {:ok, %{membership_id: membership_id}} =
        Auth.fetch_session_by_token(session_token(conn, account), account.id)

      [event] =
        Emisar.Audit.Event.Query.all()
        |> Emisar.Audit.Event.Query.by_account_id(account.id)
        |> Emisar.Audit.Event.Query.by_event_type("user.signed_in")
        |> Emisar.Audit.Event.Query.by_target_id(membership_id)
        |> Repo.all()

      assert event.payload["method"] == "sso"
    end

    test "an SSO session is exempt from the account's require_mfa (decision 4)", %{conn: conn} do
      account = enterprise_account()
      account = Fixtures.Accounts.set_account_settings(account, %{require_mfa: true})
      provider = provider_fixture(account, satisfies_mfa: true)

      claims = %{
        "sub" => "okta|mfa-exempt",
        "email" => "exempt@acme.test",
        "email_verified" => "true"
      }

      logged_in =
        conn
        |> stash_callback(provider)
        |> get(~p"/sign_in/sso/callback", %{"_claims" => claims})

      token = session_token(logged_in, account)

      assert {:ok, %Emisar.Auth.UserToken{mfa_verified_at: %DateTime{}}} =
               Auth.fetch_session_by_token(token, account.id)

      # Follow both redirects into the protected account dashboard. Merely
      # reaching `/app` does not exercise the account compliance hook.
      authed = logged_in |> recycle() |> get(~p"/app")
      assert authed.status == 302
      slugged = authed |> recycle() |> get(redirected_to(authed))
      assert html_response(slugged, 200)
    end

    test "a satisfies_mfa:false provider's SSO session is NOT exempt from require_mfa", %{
      conn: conn
    } do
      account = enterprise_account()
      account = Fixtures.Accounts.set_account_settings(account, %{require_mfa: true})
      provider = provider_fixture(account, satisfies_mfa: false)

      claims = %{
        "sub" => "okta|nomfa",
        "email" => "nomfa@acme.test",
        "email_verified" => "true"
      }

      logged_in =
        conn
        |> stash_callback(provider)
        |> get(~p"/sign_in/sso/callback", %{"_claims" => claims})

      # The provider does NOT satisfy MFA, so require_mfa still funnels this
      # SSO user into TOTP setup (the satisfies_mfa flag is enforced). Bare
      # /app forwards to the account slug; the slugged dashboard's
      # :ensure_account_compliant on_mount is what redirects to /app/mfa_setup.
      authed = logged_in |> recycle() |> get(~p"/app")
      assert authed.status == 302
      slugged = authed |> recycle() |> get(redirected_to(authed))
      assert slugged.status == 302
      assert redirected_to(slugged) =~ "/mfa_setup"
    end

    test "no stash flashes 'expired' and redirects to /sign_in", %{conn: conn} do
      conn =
        conn
        |> init_test_session(%{})
        |> get(~p"/sign_in/sso/callback", %{"_claims" => %{"sub" => "x"}})

      assert redirected_to(conn) == ~p"/sign_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "expired"
      refute get_session(conn, :sessions)
    end

    test "an address another member took during sign-in is refused with an explanation", %{
      conn: conn
    } do
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, MemberEmailTakenOIDC)
      provider = provider_fixture(enterprise_account())

      log =
        capture_log(fn ->
          refused =
            conn
            |> stash_callback(provider)
            |> get(~p"/sign_in/sso/callback", %{"code" => "AUTH_CODE_SENTINEL"})

          assert redirected_to(refused) == ~p"/sign_in"

          assert Phoenix.Flash.get(refused.assigns.flash, :error) ==
                   "Another member of this workspace already uses your email address, so single sign-on could not add you. Try again, or ask your team admin."

          refute get_session(refused, :sessions)
          refute get_session(refused, @stash_key)
        end)

      assert log =~ "sso_callback_failed reason=member_email_taken"
    end

    test "an unmapped complete_auth error gets the generic fallback copy", %{conn: conn} do
      # every recognised failure (`:member_email_taken`,
      # `:identity_pending_approval`, `:email_domain_not_allowed`, missing stash)
      # has tailored copy; anything else (here an IdP/transport failure surfaced by
      # `complete_auth`) falls to one generic "try again, or contact your admin"
      # message rather than leaking the raw reason or 500-ing. No session is created.
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, FailingOIDC)
      account = enterprise_account()
      provider = provider_fixture(account)

      conn =
        conn
        |> stash_callback(provider)
        |> get(~p"/sign_in/sso/callback", %{"_claims" => %{"sub" => "okta|boom"}})

      assert redirected_to(conn) == ~p"/sign_in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Single sign-on failed"
      refute get_session(conn, :sessions)
    end

    test "a token response with no id_token is a shaped failure, not a crash", %{conn: conn} do
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, NoIdTokenOIDC)
      provider = provider_fixture(enterprise_account())

      log =
        capture_log(fn ->
          failed =
            conn
            |> stash_callback(provider)
            |> get(~p"/sign_in/sso/callback", %{"code" => "AUTH_CODE_SENTINEL"})

          assert redirected_to(failed) == ~p"/sign_in"
          assert Phoenix.Flash.get(failed.assigns.flash, :error) =~ "Single sign-on failed"
          refute get_session(failed, :sessions)
        end)

      assert log =~ "sso_callback_failed reason=token_response_invalid"
    end

    test "a throttled callback is logged as rate_limited, creating no session", %{conn: conn} do
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, RateLimitedCallbackOIDC)
      provider = provider_fixture(enterprise_account())

      log =
        capture_log(fn ->
          failed =
            conn
            |> stash_callback(provider)
            |> get(~p"/sign_in/sso/callback", %{"code" => "AUTH_CODE_SENTINEL"})

          assert redirected_to(failed) == ~p"/sign_in"
          assert Phoenix.Flash.get(failed.assigns.flash, :error) =~ "Single sign-on failed"
          refute get_session(failed, :sessions)
        end)

      assert log =~ "sso_callback_failed reason=rate_limited"
    end

    test "callback logs one bounded reason without tokens, claims, body, or TLS material", %{
      conn: conn
    } do
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, SensitiveCallbackOIDC)
      provider = provider_fixture(enterprise_account())

      log =
        capture_log(fn ->
          failed =
            conn
            |> stash_callback(provider)
            |> get(~p"/sign_in/sso/callback", %{"code" => "AUTH_CODE_SENTINEL"})

          assert redirected_to(failed) == ~p"/sign_in"
          refute get_session(failed, :sessions)
        end)

      assert log =~ "sso_callback_failed reason=idp_request_rejected"
      assert_receive :sensitive_callback_oidc_called
      refute_sensitive_log(log)
      refute log =~ "AUTH_CODE_SENTINEL"
    end

    test "an unknown nested callback failure uses the redacted fallback without log injection", %{
      conn: conn
    } do
      Emisar.Config.put_override(:emisar, :sso_oidc_impl, SensitiveFallbackOIDC)
      provider = provider_fixture(enterprise_account())

      log =
        capture_log(fn ->
          failed =
            conn
            |> stash_callback(provider)
            |> get(~p"/sign_in/sso/callback", %{"code" => "AUTH_CODE_SENTINEL"})

          assert redirected_to(failed) == ~p"/sign_in"
          refute get_session(failed, :sessions)
        end)

      assert log =~ "sso_callback_failed reason=redacted_failure"
      assert_receive :sensitive_fallback_oidc_called
      refute_sensitive_log(log)
      refute log =~ "AUTH_CODE_SENTINEL"
      refute log =~ "forged_event reason=ok"
    end
  end

  defp refute_sensitive_log(log) do
    for sentinel <- [
          "ID_TOKEN_SENTINEL",
          "ACCESS_TOKEN_SENTINEL",
          "REFRESH_TOKEN_SENTINEL",
          "CLAIMS_SENTINEL",
          "CLIENT_SECRET_SENTINEL",
          "RAW_IDP_BODY_SENTINEL",
          "TLS_CA_SENTINEL",
          "FORGED_LOG_LINE_SENTINEL"
        ] do
      refute log =~ sentinel
    end
  end

  defp member_mfa_reset_controller_fixture(conn) do
    {actor, account, _subject} = Fixtures.Subjects.owner_subject(%{plan: "enterprise"})
    provider = provider_fixture(account, satisfies_mfa: true)

    identity =
      Fixtures.SSO.create_user_identity(%{
        account_id: account.id,
        provider_id: provider.id,
        membership: actor,
        provider_identifier: "reset-controller-sub"
      })

    conn =
      log_in_member(conn, actor, auth_method: :sso, user_identity_id: identity.id, mfa: true)

    %{
      account: account,
      actor: actor,
      conn: conn,
      identity: identity,
      provider: provider,
      session_token: session_token(conn, account),
      target: enrolled_target(account)
    }
  end

  defp actor_token_count(reset) do
    Auth.UserToken.Query.by_membership(reset.account.id, reset.actor.id)
    |> Repo.aggregate(:count)
  end

  defp enrolled_target(account) do
    [account_id: account.id, role: "operator"]
    |> Fixtures.Memberships.create_membership()
    |> Fixtures.Memberships.set_mfa_state(
      mfa_secret: Emisar.Auth.generate_mfa_secret(),
      mfa_enabled_at: DateTime.utc_now(),
      mfa_recovery_codes: []
    )
  end

  defp identity_link_controller_fixture(conn, opts \\ []) do
    {owner, account, _subject} = Fixtures.Subjects.owner_subject(%{plan: "enterprise"})
    provider = provider_fixture(account, enabled: Keyword.get(opts, :enabled, true))
    conn = log_in_member(conn, owner)
    session_token = session_token(conn, account)
    session_digest = Crypto.hash(session_token)
    subject = Fixtures.Subjects.subject_for(owner, session: session_token)

    assert {:ok, :email} = Auth.begin_oidc_identity_step_up(provider.id, provider.name, subject)
    assert_received {:email, email}

    assert {:ok, proof} =
             Auth.confirm_oidc_identity_step_up(
               provider.id,
               Fixtures.Auth.code_from_email(email),
               subject
             )

    handoff =
      OIDCIdentityHandoff.sign(%{
        actor_membership_id: owner.id,
        actor_session_token_digest: session_digest,
        account_id: account.id,
        provider_id: provider.id,
        proof: proof
      })

    %{
      account: account,
      conn: conn,
      handoff: handoff,
      membership: owner,
      provider: provider,
      session_digest: session_digest,
      session_token: session_token
    }
  end
end
