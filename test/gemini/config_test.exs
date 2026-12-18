defmodule Gemini.ConfigTest do
  use ExUnit.Case, async: false

  alias Gemini.Config

  import Gemini.Test.ModelHelpers

  @current_stable_models %{
    argon_4: "gemini-4-argon",
    flash_3_8: "gemini-3.8-flash",
    live_3_8: "gemini-3.8-live",
    flash_3_8_tts: "gemini-3.8-flash-tts",
    flash_3_8_lite_tts: "gemini-3.8-flash-lite-tts",
    flash_3_6: "gemini-3.6-flash",
    flash_3_5: "gemini-3.5-flash",
    flash_3_5_lite: "gemini-3.5-flash-lite",
    flash_3_1_lite: "gemini-3.1-flash-lite",
    flash_3_1_image: "gemini-3.1-flash-image",
    flash_3_1_lite_image: "gemini-3.1-flash-lite-image",
    pro_3_image: "gemini-3-pro-image"
  }

  # All environment variables that Config reads from
  @env_vars ~w(
    GEMINI_API_KEY
    GOOGLE_CLOUD_PROJECT
    GOOGLE_CLOUD_LOCATION
    VERTEX_PROJECT_ID
    VERTEX_LOCATION
    VERTEX_ACCESS_TOKEN
    VERTEX_SERVICE_ACCOUNT
    VERTEX_JSON_FILE
  )

  @app_env_keys [
    {:gemini, :auth},
    {:gemini, :api_key},
    {:gemini_ex, :auth},
    {:gemini_ex, :api_key}
  ]

  setup do
    # Save all original environment variables
    original_env = Enum.map(@env_vars, fn key -> {key, Gemini.Env.get(key)} end)

    original_app_env =
      Enum.map(@app_env_keys, fn {app, key} -> {app, key, Application.get_env(app, key)} end)

    Enum.each(@app_env_keys, fn {app, key} -> Application.delete_env(app, key) end)

    on_exit(fn ->
      # Restore all original environment variables
      Enum.each(original_env, fn
        {key, nil} -> Gemini.Env.delete(key)
        {key, value} -> Gemini.Env.put(key, value)
      end)

      Enum.each(original_app_env, fn
        {app, key, nil} -> Application.delete_env(app, key)
        {app, key, value} -> Application.put_env(app, key, value)
      end)
    end)

    %{original_env: original_env}
  end

  # Helper to clear all config-related env vars for isolated tests
  defp clear_all_auth_env_vars do
    Enum.each(@env_vars, &Gemini.Env.delete/1)
  end

  describe "get/0" do
    test "returns default gemini configuration when no environment variables set" do
      clear_all_auth_env_vars()

      config = Config.get()

      assert config.auth_type == :gemini
      assert config.api_key == nil
      assert config.model == default_model()
    end

    test "detects gemini auth type when GEMINI_API_KEY is set" do
      clear_all_auth_env_vars()
      Gemini.Env.put("GEMINI_API_KEY", "test-key")

      config = Config.get()

      assert config.auth_type == :gemini
      assert config.api_key == "test-key"
    end

    test "prefers application api_key over GEMINI_API_KEY" do
      clear_all_auth_env_vars()
      Gemini.Env.put("GEMINI_API_KEY", "env-key")
      Application.put_env(:gemini_ex, :api_key, "app-key")

      config = Config.get()

      assert config.auth_type == :gemini
      assert config.api_key == "app-key"
    end

    test "detects vertex auth type when GOOGLE_CLOUD_PROJECT is set" do
      clear_all_auth_env_vars()
      Gemini.Env.put("GOOGLE_CLOUD_PROJECT", "test-project")
      Gemini.Env.put("GOOGLE_CLOUD_LOCATION", "us-central1")

      config = Config.get()

      assert config.auth_type == :vertex
      assert config.project_id == "test-project"
      assert config.location == "us-central1"
    end

    test "gemini takes priority when both auth types are available" do
      clear_all_auth_env_vars()
      Gemini.Env.put("GEMINI_API_KEY", "test-key")
      Gemini.Env.put("GOOGLE_CLOUD_PROJECT", "test-project")
      Gemini.Env.put("GOOGLE_CLOUD_LOCATION", "us-central1")

      config = Config.get()

      assert config.auth_type == :gemini
      assert config.api_key == "test-key"
    end
  end

  describe "get/1" do
    test "allows overriding auth_type" do
      clear_all_auth_env_vars()
      Gemini.Env.put("GEMINI_API_KEY", "test-key")

      config =
        Config.get(auth_type: :vertex, project_id: "override-project", location: "us-west1")

      assert config.auth_type == :vertex
      assert config.project_id == "override-project"
      assert config.location == "us-west1"
    end

    test "allows overriding specific fields while keeping detection" do
      clear_all_auth_env_vars()
      Gemini.Env.put("GEMINI_API_KEY", "test-key")

      config = Config.get(model: default_model())

      assert config.auth_type == :gemini
      assert config.api_key == "test-key"
      assert config.model == default_model()
    end
  end

  describe "default_model/0" do
    test "returns default model" do
      assert Config.default_model() == default_model()
    end
  end

  describe "auth_config/0" do
    test "uses runtime configure env stored under :gemini app" do
      original_env =
        Enum.map(
          ~w(GEMINI_API_KEY GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_LOCATION VERTEX_SERVICE_ACCOUNT VERTEX_JSON_FILE VERTEX_ACCESS_TOKEN VERTEX_PROJECT_ID VERTEX_LOCATION),
          fn key -> {key, Gemini.Env.get(key)} end
        )

      Enum.each(original_env, fn {key, _} -> Gemini.Env.delete(key) end)

      Application.put_env(:gemini, :auth, %{type: :gemini, credentials: %{api_key: "runtime-key"}})

      on_exit(fn ->
        Application.delete_env(:gemini, :auth)

        Enum.each(original_env, fn
          {key, nil} -> Gemini.Env.delete(key)
          {key, value} -> Gemini.Env.put(key, value)
        end)
      end)

      assert %{type: :gemini, credentials: %{api_key: "runtime-key"}} = Config.auth_config()
    end

    test "prefers application api_key over GEMINI_API_KEY" do
      clear_all_auth_env_vars()
      Gemini.Env.put("GEMINI_API_KEY", "env-key")
      Application.put_env(:gemini_ex, :api_key, "app-key")

      assert %{type: :gemini, credentials: %{api_key: "app-key"}} = Config.auth_config()
    end
  end

  describe "get_auth_config/1 account precedence" do
    test "application Gemini account wins over ambient key" do
      clear_all_auth_env_vars()
      Gemini.Env.put("GEMINI_API_KEY", "ambient-key")

      Application.put_env(:gemini, :auth, %{
        type: :gemini,
        credentials: %{api_key: "configured-key"}
      })

      assert Config.get_auth_config(:gemini) == %{api_key: "configured-key"}
    end

    test "application Vertex account and token win while ambient values only fill gaps" do
      clear_all_auth_env_vars()
      Gemini.Env.put("VERTEX_PROJECT_ID", "ambient-project")
      Gemini.Env.put("VERTEX_LOCATION", "ambient-location")
      Gemini.Env.put("VERTEX_ACCESS_TOKEN", "ambient-token")

      Application.put_env(:gemini, :auth, %{
        type: :vertex_ai,
        credentials: %{
          project_id: "configured-project",
          location: "configured-location",
          access_token: "configured-token"
        }
      })

      assert Config.get_auth_config(:vertex_ai) == %{
               project_id: "configured-project",
               location: "configured-location",
               access_token: "configured-token"
             }
    end
  end

  describe "api_key/0" do
    test "prefers application config over GEMINI_API_KEY" do
      clear_all_auth_env_vars()
      Gemini.Env.put("GEMINI_API_KEY", "env-key")
      Application.put_env(:gemini_ex, :api_key, "app-key")

      assert Config.api_key() == "app-key"
    end
  end

  describe "detect_auth_type/1" do
    test "returns :gemini when api_key is present" do
      config = %{api_key: "test-key"}
      assert Config.detect_auth_type(config) == :gemini
    end

    test "returns :vertex when project_id is present" do
      config = %{project_id: "test-project"}
      assert Config.detect_auth_type(config) == :vertex
    end

    test "returns :gemini when both are present (gemini priority)" do
      config = %{api_key: "test-key", project_id: "test-project"}
      assert Config.detect_auth_type(config) == :gemini
    end

    test "returns :gemini as default when neither is present" do
      config = %{}
      assert Config.detect_auth_type(config) == :gemini
    end
  end

  describe "model registry integration" do
    test "current stable Gemini models are available through the universal config registry" do
      Enum.each(@current_stable_models, fn {key, code} ->
        assert Config.get_model(key) == code
        assert Config.model_available?(key, :gemini)
        assert Config.model_available?(key, :vertex_ai)
        assert %{code: ^code, track: :stable} = Config.model_info(key)
      end)

      assert Config.model_available?(:flash_3_8, :vertex_ai)
      assert Config.model_available?(:flash_3_7, :vertex_ai)
      assert %{code: "gemini-3.7-flash", track: :deprecated} = Config.model_info(:flash_3_7)

      assert Config.get_model(:latest) == "gemini-4-argon"
      assert Config.get_model(:stable) == "gemini-3.8-flash"
      assert Config.get_model(:default_universal) == "gemini-3.5-flash-lite"
      assert Config.default_model_for(:vertex_ai) == "gemini-3.5-flash-lite"
      assert Config.model_available?(:helium, :gemini)
      assert Config.model_available?(:helium, :vertex_ai)
      assert Config.model_available?(:neon_4, :vertex_ai)
      assert Config.model_available?(:hydrogen_4, :gemini)
    end

    test "model_info/1 resolves metadata for key and raw model name" do
      assert %{code: "gemini-3.1-pro-preview"} = Config.model_info(:pro_3_1_preview)
      assert %{code: "gemini-3.1-pro-preview"} = Config.model_info("gemini-3.1-pro-preview")
    end

    test "model_supports?/3 checks capability support state" do
      assert Config.model_supports?(:pro_3_1_preview, :thinking)
      refute Config.model_supports?(:pro_3_1_preview, :live_api)
      assert Config.model_supports?(:flash_2_0, :thinking, :experimental)
    end

    test "models_with_capability/2 lists supported live_api models" do
      live_models = Config.models_with_capability(:live_api)

      assert "gemini-2.5-flash-native-audio-preview-12-2025" in live_models
    end
  end
end
