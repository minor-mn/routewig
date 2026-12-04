require "./spec_helper"

private class ClientIpTestRouter
  include Routewig::Router

  def whoami(req : Routewig::Request)
    Routewig::Response.new(200, body: "#{req.client_ip || "nil"}|#{req.remote_ip || "nil"}")
  end
end

private def build_client_ip_router : ClientIpTestRouter
  yaml = <<-YAML
  openapi: 3.0.3
  info:
    title: ClientIP
    version: 1.0.0
  paths:
    /whoami:
      get:
        operationId: whoami
        responses:
          "200":
            description: ok
  YAML
  router = ClientIpTestRouter.new
  router.load_openapi_yaml(yaml)
  router
end

private def dispatch_with_remote(
  router : ClientIpTestRouter,
  remote_ip : String?,
  headers : HTTP::Headers = HTTP::Headers.new,
) : String
  req = HTTP::Request.new("GET", "/whoami", headers)
  if remote_ip
    req.remote_address = Socket::IPAddress.new(remote_ip, 54321)
  end
  io = IO::Memory.new
  res = HTTP::Server::Response.new(io)
  ctx = HTTP::Server::Context.new(req, res)
  router.call(ctx)
  res.close
  io.rewind
  HTTP::Client::Response.from_io(io).body
end

describe "Request#client_ip and Router#trusted_proxies" do
  it "resolves client_ip via X-Real-IP, X-Forwarded-For fallback, and remote_ip using default local trusted proxies" do
    router = build_client_ip_router
    router.trusted_proxies.should eq(Routewig::TrustedProxy::DEFAULT_LOCAL_CIDRS)

    # No proxy headers -> returns remote_ip as-is
    dispatch_with_remote(router, "127.0.0.1").should eq("127.0.0.1|127.0.0.1")
    dispatch_with_remote(router, "192.168.1.50").should eq("192.168.1.50|192.168.1.50")

    # Local network proxies prefer X-Real-IP over X-Forwarded-For
    both_headers = HTTP::Headers{
      "X-Real-IP"       => "203.0.113.10",
      "X-Forwarded-For" => "198.51.100.77, 203.0.113.10",
    }
    dispatch_with_remote(router, "127.0.0.1", both_headers).should eq("203.0.113.10|127.0.0.1")
    dispatch_with_remote(router, "10.0.0.5", both_headers).should eq("203.0.113.10|10.0.0.5")
    dispatch_with_remote(router, "172.16.0.2", both_headers).should eq("203.0.113.10|172.16.0.2")
    dispatch_with_remote(router, "192.168.0.1", both_headers).should eq("203.0.113.10|192.168.0.1")
    dispatch_with_remote(router, "::1", both_headers).should eq("203.0.113.10|::1")
    dispatch_with_remote(router, "fd00::1", both_headers).should eq("203.0.113.10|fd00::1")

    # Fallback to X-Forwarded-For (strips trusted hops from right, resisting leftmost spoofing)
    xff_only = HTTP::Headers{"X-Forwarded-For" => "1.2.3.4, 203.0.113.5, 10.1.2.3"}
    dispatch_with_remote(router, "127.0.0.1", xff_only).should eq("203.0.113.5|127.0.0.1")

    # Invalid X-Real-IP falls back to X-Forwarded-For or remote_ip
    bad_real_with_xff = HTTP::Headers{
      "X-Real-IP"       => "not-an-ip",
      "X-Forwarded-For" => "203.0.113.99",
    }
    dispatch_with_remote(router, "127.0.0.1", bad_real_with_xff).should eq("203.0.113.99|127.0.0.1")
    dispatch_with_remote(router, "127.0.0.1", HTTP::Headers{"X-Real-IP" => "not-an-ip"}).should eq("127.0.0.1|127.0.0.1")

    # Public IP is untrusted -> ignores proxy headers
    dispatch_with_remote(router, "198.51.100.9", both_headers).should eq("198.51.100.9|198.51.100.9")
  end

  it "supports custom CIDR / empty trusted_proxies overrides and rejects invalid entries" do
    router = build_client_ip_router

    # Disable proxy header trust completely
    router.trusted_proxies = [] of String
    router.trusted_proxies.should be_empty
    headers = HTTP::Headers{
      "X-Real-IP"       => "203.0.113.10",
      "X-Forwarded-For" => "203.0.113.20",
    }
    dispatch_with_remote(router, "127.0.0.1", headers).should eq("127.0.0.1|127.0.0.1")

    # Custom IPv6 CIDR
    router.trusted_proxies = ["fc00::/7"]
    v6_headers = HTTP::Headers{"X-Real-IP" => "2001:db8::42"}
    dispatch_with_remote(router, "fd12:3456:789a::1", v6_headers).should eq("2001:db8::42|fd12:3456:789a::1")
    dispatch_with_remote(router, "2001:db8::1", v6_headers).should eq("2001:db8::1|2001:db8::1")

    # Invalid CIDR raises ArgumentError
    expect_raises(ArgumentError) do
      router.trusted_proxies = ["127.0.0.1", "invalid/cidr"]
    end
  end
end
