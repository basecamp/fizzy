require "test_helper"

class Oauth::ClientTest < ActiveSupport::TestCase
  test "generates client_id on create" do
    client = Oauth::Client.create!(name: "Test", redirect_uris: %w[ http://127.0.0.1:8888/callback ])
    assert_equal 32, client.client_id.length
    assert_match(/\A[a-zA-Z0-9]+\z/, client.client_id)
  end

  test "client_id must be unique" do
    existing = oauth_clients(:mcp_client)
    client = Oauth::Client.new(name: "Dupe", client_id: existing.client_id, redirect_uris: %w[ http://127.0.0.1/cb ])
    assert_not client.valid?
    assert_includes client.errors[:client_id], "has already been taken"
  end

  test "name is required" do
    client = Oauth::Client.new(redirect_uris: %w[ http://127.0.0.1/cb ])
    assert_not client.valid?
    assert_includes client.errors[:name], "can't be blank"
  end

  test "redirect_uris required" do
    client = Oauth::Client.new(name: "Test")
    assert_not client.valid?
    assert_includes client.errors[:redirect_uris], "can't be blank"
  end

  test "dynamically registered clients can use https URIs" do
    client = Oauth::Client.new(
      name: "Hosted Connector",
      redirect_uris: %w[ https://connector.example.com/callback ],
      dynamically_registered: true
    )
    assert client.valid?
  end

  test "dynamically registered clients may add an https host on any plain host we don't run" do
    %w[ https://vscode.dev/redirect https://CONNECTOR.example.com/callback https://elsewhere.example/callback ].each do |uri|
      assert Oauth::Client.new(name: "Hosted", redirect_uris: [ uri ], dynamically_registered: true).valid?, uri
    end

    ours = Oauth::Client.new(name: "Ours", redirect_uris: %w[ https://app.fizzy.do/callback ], dynamically_registered: true)
    assert_not ours.valid?
    assert_includes ours.errors[:redirect_uris], "names an https host this server runs, which dynamic registration can't use: app.fizzy.do"
  end

  test "a client keeps an https host of ours stored before the rule, but can't add another" do
    client = Oauth::Client.create!(name: "Hosted", redirect_uris: %w[ https://connector.example.com/callback ], dynamically_registered: true)
    client.update_column :redirect_uris, %w[ https://connector.example.com/callback https://app.fizzy.do/callback ]

    assert client.reload.update(name: "Renamed")
    assert client.update(redirect_uris: %w[ https://app.fizzy.do/callback http://127.0.0.1:8888/callback ])
    assert_not client.update(redirect_uris: %w[ https://app.fizzy.do/callback https://3.basecamp.com/callback ])
  end

  test "this install's own host is ours as a callback reads it, whatever port its URL options carry" do
    mailer = Rails.application.config.action_mailer
    saved = mailer.default_url_options
    mailer.default_url_options = { host: "App.Fizzy.localhost:3006" }

    assert Oauth.dcr_own_redirect_host?("app.fizzy.localhost")
    assert Oauth.dcr_own_redirect_host?("served.example", serving_host: "served.example")
    assert_not Oauth.dcr_own_redirect_host?("fizzy.localhost")
    assert_not Oauth.dcr_own_redirect_host?("connector.example.com")
  ensure
    mailer.default_url_options = saved
  end

  test "manually registered clients may use our hosts" do
    assert Oauth::Client.new(name: "First party", redirect_uris: %w[ https://app.fizzy.do/callback ]).valid?
  end

  test "dynamically registered clients may use the cursor and claude app schemes" do
    %w[ cursor://anysphere.cursor-mcp/oauth/callback claude://claude.ai/mcp-auth-callback/sdk CURSOR://anysphere.cursor-mcp/oauth/callback ].each do |uri|
      assert Oauth::Client.new(name: "App", redirect_uris: [ uri ], dynamically_registered: true).valid?, uri
    end
  end

  test "dynamically registered clients reject other app schemes and malformed app redirects" do
    %w[ com.example.app://callback z39.50r://host/db iris.beep://host/x javascript://x/%0aalert(1) vscode://callback
        cursor:callback cursor:/callback cursor:///callback cursor://user@anysphere.cursor-mcp/oauth/callback cursor://anysphere.cursor-mcp/oauth/callback#frag cursor:
        cursor://%65vil/callback ].each do |uri|
      assert_not Oauth::Client.new(name: "App", redirect_uris: [ uri ], dynamically_registered: true).valid?, uri
    end
  end

  test "dynamically registered clients reject plain http for non-loopback hosts" do
    client = Oauth::Client.new(
      name: "External",
      redirect_uris: %w[ http://example.com/callback ],
      dynamically_registered: true
    )
    assert_not client.valid?
    assert_includes client.errors[:redirect_uris], "must be a local loopback, https or allowed app-scheme URI for dynamically registered clients"
  end

  test "dynamically registered clients reject https loopback regardless of host case" do
    client = Oauth::Client.new(
      name: "Cased Loopback",
      redirect_uris: %w[ https://LOCALHOST:8888/callback ],
      dynamically_registered: true
    )
    assert_not client.valid?
    assert_includes client.errors[:redirect_uris], "must be a local loopback, https or allowed app-scheme URI for dynamically registered clients"
  end

  test "dynamically registered clients reject percent-encoded https loopback" do
    client = Oauth::Client.new(
      name: "Encoded Loopback",
      redirect_uris: %w[ https://%6cocalhost:8888/callback ],
      dynamically_registered: true
    )
    assert_not client.valid?
    assert_includes client.errors[:redirect_uris], "must be a local loopback, https or allowed app-scheme URI for dynamically registered clients"
  end

  test "dynamically registered clients name their redirect authority plainly" do
    %w[ https://%65vil.example/callback https://user:secret@connector.example.com/callback http://user@127.0.0.1:8888/callback
        https://connector.example.com:65536/callback https://connector.example.com:0/callback http://%5B%3A%3A1%5D:8888/callback
        https://999.999.999.999/callback https://10.1/callback https://example.123/callback https://0177.0.0.1/callback https://08.0.0.1/callback
        https://0x7f.0.0.1/callback https://example.0x1/callback ].each do |uri|
      client = Oauth::Client.new(name: "Unplain", redirect_uris: [ uri ], dynamically_registered: true)

      assert_not client.valid?, uri
      assert_includes client.errors[:redirect_uris], "must be a local loopback, https or allowed app-scheme URI for dynamically registered clients", uri
    end

    %w[ https://connector.example.com:8443/callback https://Connector.Example.com/callback http://[::1]:8888/callback http://localhost/callback
        https://203.0.113.7/callback https://3com.example/callback https://10.0.0.1/callback ].each do |uri|
      assert Oauth::Client.new(name: "Plain", redirect_uris: [ uri ], dynamically_registered: true).valid?, uri
    end
  end

  test "dynamically registered clients reject https loopback" do
    client = Oauth::Client.new(
      name: "HTTPS Loopback",
      redirect_uris: %w[ https://127.0.0.1:8888/callback ],
      dynamically_registered: true
    )
    assert_not client.valid?
    assert_includes client.errors[:redirect_uris], "must be a local loopback, https or allowed app-scheme URI for dynamically registered clients"
  end

  test "dynamically registered clients reject custom schemes" do
    client = Oauth::Client.new(
      name: "Native App",
      redirect_uris: %w[ myapp://callback ],
      dynamically_registered: true
    )
    assert_not client.valid?
    assert_includes client.errors[:redirect_uris], "must be a local loopback, https or allowed app-scheme URI for dynamically registered clients"
  end

  test "redirect URIs must not contain fragments" do
    client = Oauth::Client.new(
      name: "Fragment",
      redirect_uris: %w[ http://127.0.0.1:8888/callback#section ],
      dynamically_registered: true
    )
    assert_not client.valid?
    assert_includes client.errors[:redirect_uris], "must not contain fragments"
  end

  test "redirect URIs must not contain empty fragments" do
    client = Oauth::Client.new(
      name: "Empty Fragment",
      redirect_uris: %w[ https://connector.example.com/callback# ],
      dynamically_registered: true
    )
    assert_not client.valid?
    assert_includes client.errors[:redirect_uris], "must not contain fragments"
  end

  test "dynamically registered clients can use 127.0.0.1" do
    client = Oauth::Client.new(
      name: "Loopback",
      redirect_uris: %w[ http://127.0.0.1:9999/callback ],
      dynamically_registered: true
    )
    assert client.valid?
  end

  test "dynamically registered clients can use localhost" do
    client = Oauth::Client.new(
      name: "Localhost",
      redirect_uris: %w[ http://localhost:9999/callback ],
      dynamically_registered: true
    )
    assert client.valid?
  end

  test "dynamically registered clients can use IPv6 loopback" do
    client = Oauth::Client.new(
      name: "IPv6",
      redirect_uris: %w[ http://[::1]:9999/callback ],
      dynamically_registered: true
    )
    assert client.valid?
  end

  test "allows_redirect? matches exact URI" do
    client = Oauth::Client.new(redirect_uris: %w[ http://127.0.0.1:8888/callback ])
    assert client.allows_redirect?("http://127.0.0.1:8888/callback")
    assert_not client.allows_redirect?("http://127.0.0.1:8888/other")
  end

  test "allows_redirect? allows different ports for loopback clients" do
    client = Oauth::Client.new(redirect_uris: %w[ http://127.0.0.1:8888/callback ])
    assert client.allows_redirect?("http://127.0.0.1:9999/callback")
  end

  test "allows_redirect? lets only the port vary for loopback clients" do
    client = Oauth::Client.new(redirect_uris: %w[ http://127.0.0.1:8888/callback ])
    assert_not client.allows_redirect?("http://localhost:7777/callback")
    assert_not client.allows_redirect?("http://[::1]:7777/callback")
    assert_not client.allows_redirect?("http://127.0.0.1:9999/callback?x=1")

    localhost = Oauth::Client.new(redirect_uris: %w[ http://localhost:8888/callback ])
    assert localhost.allows_redirect?("http://localhost:9999/callback")

    with_query = Oauth::Client.new(redirect_uris: %w[ http://127.0.0.1:8888/callback?app=cli ])
    assert with_query.allows_redirect?("http://127.0.0.1:9999/callback?app=cli")
    assert_not with_query.allows_redirect?("http://127.0.0.1:9999/callback")
    assert_not with_query.allows_redirect?("http://127.0.0.1:9999/callback?app=cli&code=injected")
  end

  test "name is limited to 255 characters" do
    assert Oauth::Client.new(name: "a" * 255, redirect_uris: %w[ http://127.0.0.1/cb ]).valid?

    client = Oauth::Client.new(name: "a" * 256, redirect_uris: %w[ http://127.0.0.1/cb ])
    assert_not client.valid?
    assert client.errors[:name].any?
  end

  test "allows_redirect? varies the port only for http loopback redirects" do
    client = Oauth::Client.new(redirect_uris: %w[ https://127.0.0.1:8443/callback ])
    assert client.allows_redirect?("https://127.0.0.1:8443/callback")
    assert_not client.allows_redirect?("https://127.0.0.1:9443/callback")
  end

  test "allows_redirect? never varies a loopback port onto different userinfo" do
    client = Oauth::Client.new(redirect_uris: %w[ http://127.0.0.1:8888/callback https://connector.example.com/callback ])
    assert_not client.allows_redirect?("http://alice:secret@127.0.0.1:9999/callback")
    assert_not client.allows_redirect?("http://alice@127.0.0.1:8888/callback")
  end

  test "allows_redirect? never varies a loopback port out of the usable range" do
    client = Oauth::Client.new(redirect_uris: %w[ http://127.0.0.1:8888/callback https://connector.example.com/callback ])
    assert client.allows_redirect?("http://127.0.0.1:65535/callback")
    assert_not client.allows_redirect?("http://127.0.0.1:65536/callback")
    assert_not client.allows_redirect?("http://127.0.0.1:0/callback")
  end

  test "allows_redirect? requires matching path for loopback flexibility" do
    client = Oauth::Client.new(redirect_uris: %w[ http://127.0.0.1:8888/callback ])
    assert_not client.allows_redirect?("http://127.0.0.1:9999/other")
  end

  test "allows_redirect? never varies a loopback port onto a fragment" do
    client = oauth_clients(:mcp_client)
    assert_not client.allows_redirect?("http://127.0.0.1:9999/callback#fragment")
    assert_not client.allows_redirect?("http://127.0.0.1:9999/callback#")
  end

  test "allows_redirect? keeps loopback flexibility for mixed registrations" do
    client = Oauth::Client.new(redirect_uris: %w[ http://127.0.0.1:8888/callback https://connector.example.com/callback ])
    assert client.allows_redirect?("http://127.0.0.1:9999/callback")
    assert client.allows_redirect?("https://connector.example.com/callback")
    assert_not client.allows_redirect?("https://connector.example.com:8443/callback")

    https_loopback = Oauth::Client.new(redirect_uris: %w[ https://127.0.0.1:8443/callback https://connector.example.com/callback ])
    assert https_loopback.allows_redirect?("https://127.0.0.1:8443/callback")
    assert_not https_loopback.allows_redirect?("https://127.0.0.1:9443/callback")
  end

  test "allows_scope? checks client scopes" do
    client = Oauth::Client.new(scopes: %w[ read write ])
    assert client.allows_scope?("read")
    assert client.allows_scope?("write")
    assert client.allows_scope?("read write")
    assert_not client.allows_scope?("admin")
    assert_not client.allows_scope?("read admin")
    assert_not client.allows_scope?("")
  end

  test "allows_scope? weighs a request without offline_access, which can't stand alone" do
    client = Oauth::Client.new(scopes: %w[ read ])
    assert client.allows_scope?("read offline_access")
    assert_not client.allows_scope?("write offline_access")
    assert_not client.allows_scope?("offline_access")
    assert_not client.allows_scope?("admin offline_access")
  end

  test "default scopes are set" do
    client = Oauth::Client.new(name: "Test", redirect_uris: %w[ http://127.0.0.1/cb ])
    assert_equal %w[ read ], client.scopes
  end

  test "confidential clients generate a client secret on create" do
    client = Oauth::Client.create!(
      name: "Confidential",
      redirect_uris: %w[ https://connector.example.com/callback ],
      token_endpoint_auth_method: "client_secret_post"
    )
    assert client.confidential?
    assert_match(/\Afizzy_cs_[1-9A-HJ-NP-Za-km-z]{44}\z/, client.raw_client_secret)
    assert_equal TokenDigester.digest(client.raw_client_secret), client.reload.client_secret_digest
  end

  SECRET_REDIRECT_ERROR = "must all be https to a remote host for a dynamically registered client holding a secret"

  test "a dynamically registered client holding a secret calls back only over https to a remote host" do
    OauthDeviceRedirectsTestHelper::DEVICE_REDIRECTS.each do |uri|
      Oauth::Client::SECRET_AUTH_METHODS.each do |auth_method|
        client = Oauth::Client.new(name: "Hosted", redirect_uris: [ uri ], token_endpoint_auth_method: auth_method, dynamically_registered: true)

        assert_not client.valid?, "#{auth_method} #{uri}"
        assert_includes client.errors[:redirect_uris], SECRET_REDIRECT_ERROR, "#{auth_method} #{uri}"
      end
    end
  end

  test "a dynamically registered client holding a secret may call back over https to any remote host" do
    Oauth::Client::SECRET_AUTH_METHODS.each do |auth_method|
      client = Oauth::Client.new(name: "Hosted", token_endpoint_auth_method: auth_method, dynamically_registered: true,
        redirect_uris: %w[ https://connector.example.com/callback https://203.0.113.7/callback https://[2001:db8::1]/callback ])

      assert client.valid?, auth_method
    end
  end

  test "public and operator-provisioned clients keep their loopback and app-scheme callbacks" do
    uris = %w[ http://127.0.0.1:8888/callback cursor://anysphere.cursor-mcp/oauth/callback ]

    assert Oauth::Client.new(name: "Public", redirect_uris: uris, dynamically_registered: true).valid?
    assert Oauth::Client.new(name: "Provisioned", redirect_uris: %w[ http://127.0.0.1:8888/callback ], token_endpoint_auth_method: "client_secret_post").valid?
  end

  test "a client holding a secret stored before the rule keeps its callbacks, but can't add or turn confidential onto a device one" do
    client = Oauth::Client.create!(name: "Hosted", redirect_uris: %w[ https://connector.example.com/callback ], token_endpoint_auth_method: "client_secret_post", dynamically_registered: true)
    client.update_column :redirect_uris, %w[ http://127.0.0.1:8888/callback ]

    assert client.reload.update(name: "Renamed")
    assert_not client.update(redirect_uris: %w[ http://127.0.0.1:8888/callback https://connector.example.com/callback ])
    assert_includes client.errors[:redirect_uris], SECRET_REDIRECT_ERROR

    public_client = Oauth::Client.create!(name: "Public", redirect_uris: %w[ http://127.0.0.1:8888/callback ], dynamically_registered: true)
    assert_not public_client.update(token_endpoint_auth_method: "client_secret_basic")
    assert_includes public_client.errors[:redirect_uris], SECRET_REDIRECT_ERROR
  end

  test "public clients get no client secret" do
    client = Oauth::Client.create!(name: "Public", redirect_uris: %w[ http://127.0.0.1:8888/callback ])
    assert_not client.confidential?
    assert_nil client.raw_client_secret
    assert_nil client.client_secret_digest
  end

  test "client_secret_basic clients are confidential" do
    client = Oauth::Client.create!(
      name: "Basic",
      redirect_uris: %w[ https://connector.example.com/callback ],
      token_endpoint_auth_method: "client_secret_basic"
    )
    assert client.confidential?
    assert_not_nil client.raw_client_secret
  end

  test "token_endpoint_auth_method must be supported" do
    client = Oauth::Client.new(
      name: "JWT",
      redirect_uris: %w[ http://127.0.0.1/cb ],
      token_endpoint_auth_method: "private_key_jwt"
    )
    assert_not client.valid?
    assert_includes client.errors[:token_endpoint_auth_method], "is not included in the list"
  end

  test "authenticate_secret" do
    client = oauth_clients(:confidential_client)
    assert client.authenticate_secret("confidential_secret_789")
    assert_not client.authenticate_secret("wrong")
    assert_not client.authenticate_secret("")
    assert_not client.authenticate_secret(nil)
    assert_not client.authenticate_secret([ "confidential_secret_789" ])
    assert_not oauth_clients(:mcp_client).authenticate_secret("confidential_secret_789")
  end

  test "trusted scope" do
    trusted = Oauth::Client.trusted
    assert trusted.all?(&:trusted?)
  end

  test "dynamically_registered scope" do
    dcr_clients = Oauth::Client.dynamically_registered
    assert dcr_clients.all?(&:dynamically_registered?)
  end

  test "access_tokens are the tokens issued to the client" do
    client = oauth_clients(:mcp_client)
    token = identities(:david).access_tokens.create!(oauth_client: client)

    assert_equal [ token ], client.access_tokens.to_a
  end

  test "redirect URIs are bounded in number and length" do
    assert_not Oauth::Client.new(name: "Many", redirect_uris: (1..11).map { |port| "http://127.0.0.1:#{port}/cb" }).valid?
    assert_not Oauth::Client.new(name: "Long", redirect_uris: [ "http://127.0.0.1/#{"a" * 2000}" ]).valid?
    assert Oauth::Client.new(name: "Ten", redirect_uris: (1..10).map { |port| "http://127.0.0.1:#{port}/cb" }).valid?
  end

  test "cleanup destroys dynamically registered clients left without a grant for the retention period" do
    stale = travel_to(31.days.ago) { register_client }

    Oauth::Client.cleanup

    assert_not Oauth::Client.exists?(stale.id)
  end

  test "cleanup destroys metadata document clients left without a grant for the retention period" do
    stale = travel_to(31.days.ago) { register_metadata_document_client }
    recent = travel_to(29.days.ago) { register_metadata_document_client(client_id: "https://claude.ai/recent") }

    Oauth::Client.cleanup

    assert_not Oauth::Client.exists?(stale.id)
    assert Oauth::Client.exists?(recent.id)
  end

  test "a metadata document client is held to self-registered redirects, and none is vetted but loopback" do
    client = Oauth::Client.new name: "Claude", client_id: "https://claude.ai/client.json", client_id_metadata_document: true, redirect_uris: %w[ http://claude.ai/callback ]
    assert_not client.valid?

    client.redirect_uris = %w[ https://claude.ai/callback http://127.0.0.1:9000/callback ]
    assert client.valid?
    assert_not client.vetted_redirect?("https://claude.ai/callback")
    assert client.vetted_redirect?("http://127.0.0.1:9000/callback")
  end

  test "a provisioned client keeps the client_id it was given" do
    assert_equal "https://claude.ai/client.json", register_metadata_document_client.client_id
  end

  test "find_presented compares the client_id exactly" do
    client = register_metadata_document_client

    assert_equal client, Oauth::Client.find_presented("https://claude.ai/client.json")
    assert_nil Oauth::Client.find_presented("https://claude.ai/CLIENT.json")
    assert_nil Oauth::Client.find_presented([ "https://claude.ai/client.json" ])
  end

  test "cleanup keeps recent, granted and operator-provisioned clients" do
    recent = travel_to(30.days.ago) { register_client }
    travel_to(29.days.ago) { recent.touch }
    granted = travel_to(31.days.ago) { register_client.tap { identities(:david).access_tokens.create!(oauth_client: it) } }
    provisioned = travel_to(31.days.ago) { register_client(dynamically_registered: false, redirect_uris: %w[ https://app.example.com/cb ]) }

    Oauth::Client.cleanup

    assert Oauth::Client.exists?(recent.id)
    assert Oauth::Client.exists?(granted.id)
    assert Oauth::Client.exists?(provisioned.id)
  end

  test "cleanup destroys a dynamic registration nobody authorized within a day" do
    lapsed = travel_to(25.hours.ago) { register_client }
    pending = travel_to(23.hours.ago) { register_client }

    Oauth::Client.cleanup

    assert_not Oauth::Client.exists?(lapsed.id)
    assert Oauth::Client.exists?(pending.id)
  end

  test "cleanup keeps a dynamic registration past a day once it has been authorized" do
    granted = travel_to(2.days.ago) { register_client }
    travel_to(47.hours.ago) { identities(:david).access_tokens.create!(oauth_client: granted) }

    disconnected = travel_to(2.days.ago) { register_client }
    travel_to(47.hours.ago) { identities(:david).access_tokens.create!(oauth_client: disconnected) }
    travel_to(46.hours.ago) { disconnected.access_tokens.each(&:destroy) }

    consented = travel_to(2.days.ago) { register_client }
    travel_to(47.hours.ago) { consented.touch }

    Oauth::Client.cleanup

    assert Oauth::Client.exists?(granted.id)
    assert Oauth::Client.exists?(disconnected.id), "a client that ever held a grant keeps the full retention period"
    assert Oauth::Client.exists?(consented.id), "a client whose code is out keeps the full retention period"
  end

  test "cleanup keeps unauthorized clients that weren't dynamically registered past a day" do
    trusted = travel_to(2.days.ago) { register_client(dynamically_registered: false, trusted: true, redirect_uris: %w[ https://app.example.com/cb ]) }
    provisioned = travel_to(2.days.ago) { register_client(dynamically_registered: false, redirect_uris: %w[ https://app.example.com/cb ]) }
    metadata_document = travel_to(2.days.ago) { register_metadata_document_client }
    oauth_clients(:trusted_client, :personal_access).each { it.update_columns created_at: 2.days.ago, updated_at: 2.days.ago }

    Oauth::Client.cleanup

    assert Oauth::Client.exists?(trusted.id)
    assert Oauth::Client.exists?(provisioned.id)
    assert Oauth::Client.exists?(metadata_document.id)
    assert Oauth::Client.exists?(oauth_clients(:trusted_client).id)
    assert Oauth::Client.exists?(oauth_clients(:personal_access).id)
  end

  test "cleanup destroys an open-tier metadata document client no one has held a grant to, or used, for a day" do
    untouched = travel_to(25.hours.ago) { register_open_tier_client("untouched") }
    consented = travel_to(2.days.ago) { register_open_tier_client("consented") }
    travel_to(25.hours.ago) { consented.touch }
    disconnected = travel_to(2.days.ago) { register_open_tier_client("disconnected") }
    travel_to(47.hours.ago) { identities(:david).access_tokens.create!(oauth_client: disconnected) }
    travel_to(25.hours.ago) { disconnected.access_tokens.each(&:destroy) }

    Oauth::Client.cleanup

    assert_not Oauth::Client.exists?(untouched.id)
    assert_not Oauth::Client.exists?(consented.id), "a code is out for a minute, not a day"
    assert_not Oauth::Client.exists?(disconnected.id)
  end

  test "cleanup keeps an open-tier client used within a day, or still granted, and an allowlisted one" do
    pending = travel_to(2.days.ago) { register_open_tier_client("pending") }
    travel_to(23.hours.ago) { pending.touch }
    granted = travel_to(2.days.ago) { register_open_tier_client("granted").tap { identities(:david).access_tokens.create!(oauth_client: it) } }
    recognized = travel_to(2.days.ago) { register_metadata_document_client }

    Oauth::Client.cleanup

    assert Oauth::Client.exists?(pending.id)
    assert Oauth::Client.exists?(granted.id)
    assert Oauth::Client.exists?(recognized.id), "an allowlisted host's client keeps the full retention period"
  end

  test "destroy_if_still_unused spares an open-tier client that got a grant after it was picked" do
    client = travel_to(2.days.ago) { register_open_tier_client("picked") }
    picked = Oauth::Client.idle_metadata_documents.find(client.id)
    identities(:david).access_tokens.create!(oauth_client: client)

    assert_not picked.destroy_if_still_unused(Oauth::Client.idle_metadata_documents)
    assert Oauth::Client.exists?(client.id)
  end

  test "cleanup counts the retention period from the client's last grant, not its registration" do
    client = travel_to(60.days.ago) { register_client }
    token = travel_to(40.days.ago) { identities(:david).access_tokens.create!(oauth_client: client) }
    travel_to(1.day.ago) { token.destroy }

    Oauth::Client.cleanup
    assert Oauth::Client.exists?(client.id), "a client disconnected yesterday is not abandoned"

    travel 30.days do
      Oauth::Client.cleanup
      assert_not Oauth::Client.exists?(client.id)
    end
  end

  test "a grant that lapses restarts its client's retention period, like one the user disconnects" do
    client = travel_to(200.days.ago) { register_client }
    travel_to(100.days.ago) { identities(:david).access_tokens.create!(oauth_client: client) }

    Identity::AccessToken.cleanup
    Oauth::Client.cleanup
    assert Oauth::Client.exists?(client.id), "swept the day its last grant lapsed"
    assert_not client.access_tokens.exists?

    travel 31.days do
      Oauth::Client.cleanup
      assert_not Oauth::Client.exists?(client.id)
    end
  end

  test "cleanup carries on past a client deleted after it was picked" do
    gone, stale = travel_to(31.days.ago) { [ register_client, register_client ] }
    picked = Oauth::Client.stale.find(gone.id)
    gone.delete

    assert_nothing_raised { assert_not picked.destroy_if_still_unused }

    Oauth::Client.cleanup
    assert_not Oauth::Client.exists?(stale.id)
  end

  test "destroy_if_still_unused spares a client whose grant came and went after it was picked" do
    client = travel_to(31.days.ago) { register_client }
    picked = Oauth::Client.stale.find(client.id)
    identities(:david).access_tokens.create!(oauth_client: client).destroy

    assert_not picked.destroy_if_still_unused
    assert Oauth::Client.exists?(client.id)
  end

  test "destroy_if_still_unused spares a client that got a grant after it was picked" do
    client = travel_to(31.days.ago) { register_client }
    picked = Oauth::Client.stale.find(client.id)
    identities(:david).access_tokens.create!(oauth_client: client)

    assert_not picked.destroy_if_still_unused
    assert Oauth::Client.exists?(client.id)
  end

  # Revoking a grant locks it, and touching the client inside that transaction
  # would then wait on the client's lock. A replayed code exchange holds the
  # client's lock and waits on the grant, so the two would deadlock.
  test "a grant touches its client outside its own transaction" do
    client = register_client
    grant = identities(:david).access_tokens.create!(oauth_client: client)
    transactions = {}
    record = ->(*, payload) do
      if table = payload[:sql][/\A(?:UPDATE|DELETE FROM) [`"]?(oauth_clients|identity_access_tokens)\b/, 1]
        transactions[table] ||= Identity::AccessToken.connection.current_transaction
      end
    end

    ActiveSupport::Notifications.subscribed(record, "sql.active_record") { grant.destroy }

    assert transactions.key?("oauth_clients"), "the client was never touched"
    assert_not transactions["identity_access_tokens"].equal?(transactions["oauth_clients"]), "the client was touched inside the grant's transaction"
  end

  # A code exchange locks the client, then issues a grant. Destroying a client
  # takes the client's lock first too, so no grant can land after the cascade
  # has run and be stranded by the client's deletion.
  test "destroying a client locks it before destroying its grants" do
    client = register_client
    identities(:david).access_tokens.create!(oauth_client: client)
    statements = []
    record = ->(*, payload) { statements << payload[:sql] }

    ActiveSupport::Notifications.subscribed(record, "sql.active_record") { client.destroy }

    lock = statements.index { it.match?(/\ASELECT .*FROM [`"]?oauth_clients\b/) }
    cascade = statements.index { it.match?(/\ADELETE FROM [`"]?identity_access_tokens\b/) }
    assert lock, "the client was never locked"
    assert_operator lock, :<, cascade
  end

  test "destroying a client takes a grant issued after its grants were loaded" do
    client = register_client
    client.access_tokens.load
    late = identities(:david).access_tokens.create!(oauth_client: Oauth::Client.find(client.id))

    client.destroy

    assert_not Identity::AccessToken.exists?(late.id)
  end

  test "destroying a client takes its grants' retired refresh tokens too" do
    client = register_client
    grant = identities(:david).access_tokens.create!(oauth_client: client)
    assert grant.refresh

    assert_difference -> { Oauth::RetiredRefreshToken.count }, -1 do
      client.destroy
    end
    assert_not Identity::AccessToken.exists?(grant.id)
  end

  test "the personal access token issuer is the provisioned client" do
    assert_equal oauth_clients(:personal_access), Oauth::Client.personal_access_issuer
  end

  # A fresh install loads the schema instead of migrating.
  test "the personal access token issuer is provisioned on first use where it's missing" do
    Oauth::Client.personal_access.delete_all

    issuer = assert_difference("Oauth::Client.count", +1) { Oauth::Client.personal_access_issuer }

    assert issuer.personal_access?
    assert issuer.trusted?
    assert_not issuer.dynamically_registered?
    assert_not issuer.confidential?
    assert_empty issuer.redirect_uris
    assert_equal issuer, Oauth::Client.personal_access_issuer
  end

  # Another first use committed the issuer after this one looked and before its
  # uniqueness validation ran.
  test "the personal access token issuer is found when a concurrent first use provisioned it" do
    issuer = oauth_clients(:personal_access)
    Oauth::Client.stubs(:personal_access).returns(Oauth::Client.none).then.returns(Oauth::Client.where(id: issuer.id))

    assert_no_difference("Oauth::Client.count") do
      assert_equal issuer, Oauth::Client.personal_access_issuer
    end
  end

  test "the personal access token issuer is found when a concurrent first use won the unique index" do
    issuer = oauth_clients(:personal_access)
    Oauth::Client.stubs(:personal_access).returns(Oauth::Client.none)
    Oauth::Client.any_instance.stubs(:valid?).returns(true)

    assert_no_difference("Oauth::Client.count") do
      assert_equal issuer, Oauth::Client.personal_access_issuer
    end
  end

  test "the personal access token issuer may obtain no grant, and every other client the code and refresh grants" do
    assert_empty oauth_clients(:personal_access).grant_types
    assert_not oauth_clients(:personal_access).allows_grant_type?("authorization_code")
    assert_not oauth_clients(:personal_access).allows_grant_type?("refresh_token")

    assert oauth_clients(:mcp_client).allows_grant_type?("authorization_code")
    assert oauth_clients(:mcp_client).allows_grant_type?("refresh_token")
    assert_not oauth_clients(:mcp_client).allows_grant_type?("client_credentials")
  end

  test "the personal access token issuer has no redirect to send a code to" do
    assert_not oauth_clients(:personal_access).allows_redirect?("http://127.0.0.1:8888/callback")
  end

  test "only the personal access token issuer goes without redirect URIs" do
    client = Oauth::Client.new(name: "Unregistered", client_id: "fizzy-personal-access-impostor", redirect_uris: [])

    assert_not client.valid?
    assert client.errors[:redirect_uris].any?
  end

  test "the personal access token issuer can't be destroyed, so its tokens can't cascade away with it" do
    token = identities(:david).access_tokens.create!(oauth_client: oauth_clients(:personal_access))

    assert_not oauth_clients(:personal_access).destroy
    assert Oauth::Client.exists?(oauth_clients(:personal_access).id)
    assert Identity::AccessToken.exists?(token.id)
  end

  test "the personal access token issuer can't be destroyed with unsaved changes either" do
    issuer = oauth_clients(:personal_access)
    token = identities(:david).access_tokens.create!(oauth_client: issuer)
    issuer.assign_attributes client_id: "renamed", name: "Renamed"

    assert_not issuer.destroy
    assert Oauth::Client.exists?(issuer.id)
    assert Identity::AccessToken.exists?(token.id)
  end

  test "cleanup never sweeps the personal access token issuer, however long it goes unused" do
    oauth_clients(:personal_access).update_columns updated_at: 1.year.ago

    Oauth::Client.cleanup

    assert Oauth::Client.exists?(oauth_clients(:personal_access).id)
  end

  test "destroying a client with unsaved changes still destroys it and its grants" do
    client = Oauth::Client.create!(name: "Dirty", redirect_uris: %w[ http://127.0.0.1:8888/callback ])
    identities(:david).access_tokens.create!(oauth_client: client)
    client.name = "Renamed but never saved"

    assert_difference -> { Identity::AccessToken.count }, -1 do
      client.destroy
    end
    assert_not Oauth::Client.exists?(client.id)
  end

  test "connection_kind tells our apps, tools on this device and web apps apart" do
    assert_equal :fizzy, oauth_clients(:trusted_client).connection_kind
    assert_equal :local, oauth_clients(:mcp_client).connection_kind
    assert_equal :web, oauth_clients(:confidential_client).connection_kind
    assert_equal :local, Oauth::Client.new(redirect_uris: %w[ com.example.app:/callback http://[::1]/cb ]).connection_kind
    assert_equal :web, Oauth::Client.new(redirect_uris: %w[ http://127.0.0.1/cb https://example.com/cb ]).connection_kind
    assert_equal :local, Oauth::Client.new(redirect_uris: %w[ https://127.0.0.1/cb https://localhost:8443/cb ]).connection_kind
  end

  private
    def register_metadata_document_client(**attributes)
      Oauth::Client.create! name: "Claude", client_id: "https://claude.ai/client.json", redirect_uris: %w[ https://claude.ai/callback ], client_id_metadata_document: true, **attributes
    end

    def register_open_tier_client(name)
      register_metadata_document_client client_id: "https://#{name}.example.com/client.json", redirect_uris: [ "https://#{name}.example.com/callback" ]
    end

    def register_client(**attributes)
      Oauth::Client.create! name: "Abandoned", redirect_uris: %w[ http://127.0.0.1:8888/callback ], dynamically_registered: true, **attributes
    end
end
