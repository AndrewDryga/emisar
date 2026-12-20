defmodule Emisar.MarketingTest do
  use Emisar.DataCase, async: true
  alias Emisar.Accounts.Membership
  alias Emisar.Config
  alias Emisar.Marketing
  alias Emisar.Marketing.Signup

  describe "capture_signup/2" do
    test "stores a valid email with its source" do
      assert {:ok, %Signup{} = signup} =
               Marketing.capture_signup(%{email: "a@example.com", source: "footer"})

      assert signup.email == "a@example.com"
      assert signup.source == "footer"
    end

    test "trims surrounding whitespace" do
      assert {:ok, signup} = Marketing.capture_signup(%{email: "  b@example.com  "})
      assert signup.email == "b@example.com"
    end

    test "is idempotent — a repeat address updates the source, no duplicate row, no error" do
      assert {:ok, first} = Marketing.capture_signup(%{email: "c@example.com", source: "home"})

      assert {:ok, second} =
               Marketing.capture_signup(%{email: "c@example.com", source: "pricing"})

      assert first.id == second.id
      assert second.source == "pricing"
      assert Repo.aggregate(Signup, :count, :id) == 1
    end

    test "treats the email case-insensitively (citext) — no duplicate" do
      assert {:ok, _} = Marketing.capture_signup(%{email: "Dee@Example.com"})
      assert {:ok, _} = Marketing.capture_signup(%{email: "dee@example.com"})
      assert Repo.aggregate(Signup, :count, :id) == 1
    end

    test "rejects a malformed email" do
      assert {:error, changeset} = Marketing.capture_signup(%{email: "not-an-email"})
      assert errors_on(changeset) == %{email: ["must have the @ sign and no spaces"]}
    end

    test "requires an email" do
      assert {:error, changeset} = Marketing.capture_signup(%{source: "footer"})
      assert errors_on(changeset) == %{email: ["can't be blank"]}
    end

    test "bounds email and source input before persistence" do
      too_long_email = String.duplicate("a", 250) <> "@x.co"
      too_long_source = String.duplicate("s", 101)

      assert {:error, changeset} = Marketing.capture_signup(%{email: too_long_email})
      assert errors_on(changeset) == %{email: ["should be at most 254 byte(s)"]}

      assert {:error, changeset} =
               Marketing.capture_signup(%{email: "source@example.com", source: too_long_source})

      assert errors_on(changeset) == %{source: ["should be at most 100 character(s)"]}
    end
  end

  describe "public_page_events/3" do
    test "the signed page scope distinguishes the homepage and registration" do
      parent = self()
      click = Ecto.UUID.generate()
      ids = %{home: "home-id", registration: "registration-id"}
      Config.put_override(:emisar, :x_ads_conversions, %{event_ids: ids})

      Config.put_override(:emisar, :x_ads_conversion_sender, fn _, event ->
        send(parent, {:sent, event.event_id})
        :ok
      end)

      events = [{"page_visible", %{}}, {"page_visible", %{}}, {"sign_up_completed", %{}}]

      for path <- ["/", "/sign_up", "/pricing"] do
        assert Marketing.public_page_events(%{"path" => path}, events, %{x_click_id: click}) ==
                 :ok
      end

      assert_receive {:sent, "home-id"}
      assert_receive {:sent, "registration-id"}
      refute_receive {:sent, _}
    end
  end

  describe "signup_code_requested/1" do
    test "counts a permanent failure once without logging the click or provider response" do
      parent = self()
      click = Ecto.UUID.generate()
      Config.put_override(:emisar, :x_ads_conversions, %{event_ids: %{lead: "lead-id"}})

      Config.put_override(:emisar, :x_ads_conversion_sender, fn _, _ ->
        send(parent, {:report, self()})
        {:error, {:http, 401}}
      end)

      handler = make_ref()
      event = [:emisar, :marketing, :x_conversion]
      :ok = :telemetry.attach(handler, event, &__MODULE__.on_conversion/4, parent)
      on_exit(fn -> :telemetry.detach(handler) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Marketing.signup_code_requested(%{x_click_id: click}) == :ok
          assert_receive {:report, task}
          assert_receive {^task, %{stage: :lead, outcome: :attempted}}
          assert_receive {^task, %{stage: :lead, outcome: :failed}}
          refute_received {^task, %{outcome: :retry}}
        end)

      assert log =~ "x_ads_conversion.failed"
      refute log =~ click
    end

    test "retries a temporary rejection with the exact original event and suppresses replays" do
      parent = self()
      click = Ecto.UUID.generate()
      Config.put_override(:emisar, :x_ads_conversions, %{event_ids: %{lead: "lead-id"}})

      Config.put_override(:emisar, :x_ads_conversion_sender, fn _config, event ->
        send(parent, {:attempt, self(), event})

        receive do
          :retry -> {:error, {:http, 503}}
          :accept -> :ok
        after
          2_000 -> :ok
        end
      end)

      assert Marketing.signup_code_requested(%{x_click_id: click}) == :ok
      assert_receive {:attempt, task, %{event_id: "lead-id", x_click_id: ^click} = event}
      ref = Process.monitor(task)
      send(task, :retry)
      assert_receive {:attempt, ^task, ^event}, 1_500
      send(task, :accept)
      assert_receive {:DOWN, ^ref, :process, ^task, :normal}
      assert Marketing.signup_code_requested(%{x_click_id: click}) == :ok
      refute_receive {:attempt, _, _}
    end

    test "does not report a lead as a signup when only the signup event is configured" do
      parent = self()
      Config.put_override(:emisar, :x_ads_conversions, %{event_ids: %{signup: "signup-id"}})
      Config.put_override(:emisar, :x_ads_conversion_sender, fn _, _ -> send(parent, :sent) end)
      assert Marketing.signup_code_requested(%{x_click_id: Ecto.UUID.generate()}) == :ok
      refute_receive :sent
    end
  end

  describe "account_signed_up/2" do
    setup do
      parent = self()
      Config.put_override(:emisar, :x_ads_conversions, %{event_ids: %{signup: "signup-id"}})

      Config.put_override(:emisar, :x_ads_conversion_sender, fn _config, event ->
        send(parent, {:x_ads_signup, event})
        :ok
      end)

      %{user: %Membership{id: Ecto.UUID.generate(), email: "person@example.com"}}
    end

    test "sends only the click id, time, and opaque conversion id", %{user: user} do
      attribution = %{campaign: %{"utm_source" => "x"}, x_click_id: "click-123"}

      assert Marketing.account_signed_up(user, attribution) == :ok

      assert_receive {:x_ads_signup, event}
      assert event.event_id == "signup-id"
      assert event.x_click_id == "click-123"
      assert {:ok, _time, 0} = DateTime.from_iso8601(event.conversion_time)
      assert event.conversion_time =~ ~r/\.\d{3}Z$/
      assert byte_size(event.conversion_id) == 64
      refute inspect(event) =~ user.email
      refute inspect(event) =~ user.id
    end

    test "sends nothing without an eligible click id", %{user: user} do
      assert Marketing.account_signed_up(user, %{campaign: %{}}) == :ok
      refute_receive {:x_ads_signup, _event}
    end

    test "sends nothing when the provider is unconfigured", %{user: user} do
      Config.put_override(:emisar, :x_ads_conversions, nil)
      attribution = %{campaign: %{}, x_click_id: "disabled-click"}

      assert Marketing.account_signed_up(user, attribution) == :ok
      refute_receive {:x_ads_signup, _event}
    end
  end

  describe "erase_signup/2" do
    test "removes the captured address so an erased person is not kept on the list" do
      {:ok, _gone} = Marketing.capture_signup(%{email: "gone@example.com", source: "footer"})
      {:ok, _stays} = Marketing.capture_signup(%{email: "stays@example.com", source: "footer"})

      assert Marketing.erase_signup("  gone@example.com  ") == :ok

      refute Repo.one(Signup.Query.by_email("gone@example.com"))
      assert Repo.one(Signup.Query.by_email("stays@example.com"))
    end

    test "an address that was never captured is a no-op" do
      assert Marketing.erase_signup("never@example.com") == :ok
      refute Repo.exists?(Signup.Query.all())
    end
  end

  def on_conversion(_event, %{count: 1}, tags, pid), do: send(pid, {self(), tags})
end
