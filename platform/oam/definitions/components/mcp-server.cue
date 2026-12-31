import (
	"strings"
)

// mcp-server ComponentDefinition
//
// An MCP server managed by an Argo Rollout (blue-green) that also registers
// itself with AgentGateway. Aligned with the platform's `service-rollout`
// component (defined in appmod-blueprints, not here): it owns a dedicated
// ServiceAccount (name == context.name) and names its container context.name,
// so it is the workload's single identity anchor — attach `aws-service-identity`
// and/or `gateway-identity` traits to grant AWS / AgentGateway identities with
// no extra wiring. Workload parameters mirror `service-rollout`'s; the MCP-specific
// additions are the AgentgatewayBackend, the /mcp/<name> HTTPRoute, and an
// optional tool-level authorization policy.
//
// NOTE: the workload/SA/Service skeleton is intentionally duplicated with the
// platform's `service-rollout` (see decision log): `vela def render` renders each
// definition from a self-contained file and does not resolve local CUE imports,
// so shared-template reuse would require a cluster-registered cue.oam.dev
// Package. The duplication is the accepted, bounded cost of keeping mcp-server a
// first-class, self-contained component.
"mcp-server": {
	alias:       ""
	annotations: {}
	attributes: {
		workload: definition: {
			apiVersion: "argoproj.io/v1alpha1"
			kind:       "Rollout"
		}
		status: healthPolicy: #"isHealth: (context.output.status.phase != _|_) && (context.output.status.phase == "Healthy")"#
	}
	description: "MCP server (Argo Rollout blue-green) with a dedicated ServiceAccount and AgentGateway registration"
	labels: {}
	type: "component"
}

template: {
	output: {
		apiVersion: "argoproj.io/v1alpha1"
		kind:       "Rollout"
		metadata: {
			name:      context.name
			namespace: context.namespace
			labels: {
				"app.kubernetes.io/name":      context.name
				"app.kubernetes.io/component": "mcp-server"
			}
			if parameter.description != _|_ {
				annotations: "mcp.dev/description": parameter.description
			}
		}
		spec: {
			// Only set replicas when the developer actually asked for a count. Rendering
			// it unconditionally makes KubeVela fight any autoscaler: an HPA writes
			// spec.replicas through the Rollout's /scale subresource, KubeVela reconciles
			// it back to the declared value, and the pair flaps (observed going 2 -> 1,
			// killing a pod, -> 2). Omit the parameter to hand ownership of replicas to
			// an hpa/cpuscaler trait.
			if parameter.replicas != _|_ {
				replicas: parameter.replicas
			}
			strategy: blueGreen: {
				activeService:        context.name + "-stable"
				previewService:       context.name + "-preview"
				autoPromotionEnabled: parameter.autoPromotionEnabled
				if parameter.autoPromotionSeconds != _|_ {
					autoPromotionSeconds: parameter.autoPromotionSeconds
				}
				if parameter.scaleDownDelaySeconds != _|_ {
					scaleDownDelaySeconds: parameter.scaleDownDelaySeconds
				}
			}
			selector: matchLabels: "app.kubernetes.io/name": context.name
			template: {
				metadata: labels: "app.kubernetes.io/name": context.name
				spec: {
					serviceAccountName: context.name
					if parameter.podSecurityContext != _|_ {
						securityContext: parameter.podSecurityContext
					}
					containers: [{
						name:  context.name
						image: parameter.image
						if parameter.containerSecurityContext != _|_ {
							securityContext: parameter.containerSecurityContext
						}
						if parameter.command != _|_ {
							command: parameter.command
						}
						if parameter.args != _|_ {
							args: parameter.args
						}
						ports: [{
							name:          "mcp"
							containerPort: parameter.port
							protocol:      "TCP"
						}]
						if len(parameter.env) > 0 {
							env: parameter.env
						}
						livenessProbe: {
							if parameter.healthPath != _|_ {
								httpGet: {
									path: parameter.healthPath
									port: parameter.port
								}
							}
							if parameter.healthPath == _|_ {
								tcpSocket: port: parameter.port
							}
							initialDelaySeconds: 10
							periodSeconds:       30
						}
						readinessProbe: {
							if parameter.readinessPath != _|_ {
								httpGet: {
									path: parameter.readinessPath
									port: parameter.port
								}
							}
							if parameter.readinessPath == _|_ && parameter.healthPath != _|_ {
								httpGet: {
									path: parameter.healthPath
									port: parameter.port
								}
							}
							if parameter.readinessPath == _|_ && parameter.healthPath == _|_ {
								tcpSocket: port: parameter.port
							}
							initialDelaySeconds: 5
							periodSeconds:       10
						}
						if parameter.resources != _|_ {
							resources: parameter.resources
						}
					}]
				}
			}
		}
	}

	// ServiceAccount token subjects for allowedAgents. "<ns>/<name>" addresses an agent
	// in another namespace; a bare name means this server's namespace.
	_agentSubjects: [
		for a in parameter.allowedAgents {
			if strings.Contains(a, "/") {
				"\"system:serviceaccount:" + strings.Replace(a, "/", ":", 1) + "\""
			}
			if !strings.Contains(a, "/") {
				"\"system:serviceaccount:" + context.namespace + ":" + a + "\""
			}
		},
	]

	outputs: {
		// Dedicated ServiceAccount — the workload's identity anchor (name ==
		// context.name), so aws-service-identity / gateway-identity attach cleanly.
		serviceAccount: {
			apiVersion: "v1"
			kind:       "ServiceAccount"
			metadata: {
				name:      context.name
				namespace: context.namespace
				labels: "app.kubernetes.io/name": context.name
			}
		}

		// Stable service (active) — targeted by the AgentgatewayBackend.
		//
		// The agentgateway.dev/target label is what the backend's selector matches. It
		// exists because both the stable and preview Services carry
		// app.kubernetes.io/name, so selecting on that alone would send live sessions to
		// preview pods mid-rollout.
		stableService: {
			apiVersion: "v1"
			kind:       "Service"
			metadata: {
				name:      context.name + "-stable"
				namespace: context.namespace
				labels: {
					"app.kubernetes.io/name": context.name
					"agentgateway.dev/target": context.name
				}
				// The path agentgateway calls the MCP target at. A selector target cannot
				// carry a path (the AgentgatewayBackend CRD allows one only on static
				// targets), and a container MCP_PATH env never reaches the gateway, so
				// upstream agentgateway reads it from this Service annotation instead. This
				// is the Service the backend selector matches, so this is the copy it reads.
				annotations: "agentgateway.dev/mcp-path": parameter.mcpPath
			}
			spec: {
				selector: "app.kubernetes.io/name": context.name
				ports: [{
					name:        "mcp"
					port:        parameter.servicePort
					targetPort:  parameter.port
					protocol:    "TCP"
					appProtocol: "agentgateway.dev/mcp"
				}]
				type: "ClusterIP"
			}
		}

		// Preview service (for blue-green)
		previewService: {
			apiVersion: "v1"
			kind:       "Service"
			metadata: {
				name:      context.name + "-preview"
				namespace: context.namespace
				labels: "app.kubernetes.io/name": context.name
				// Not read by the gateway: the backend selector matches only the stable
				// Service (agentgateway.dev/target label). Kept so both Services look alike.
				annotations: "agentgateway.dev/mcp-path": parameter.mcpPath
			}
			spec: {
				selector: "app.kubernetes.io/name": context.name
				ports: [{
					name:        "mcp"
					port:        parameter.servicePort
					targetPort:  parameter.port
					protocol:    "TCP"
					appProtocol: "agentgateway.dev/mcp"
				}]
				type: "ClusterIP"
			}
		}

		// AgentgatewayBackend — a selector target matching the stable Service's
		// agentgateway.dev/target label (not a static host; see the body comment).
		mcpBackend: {
			apiVersion: "agentgateway.dev/v1alpha1"
			kind:       "AgentgatewayBackend"
			metadata: {
				name:      context.name + "-backend"
				namespace: context.namespace
				labels: "app.kubernetes.io/name": context.name
			}
			// A selector target, not a static host. This is what makes session affinity
			// possible: with a static host the gateway talks to the Service's ClusterIP and
			// kube-proxy picks a pod per connection, so the gateway has no pod to pin a
			// session to. Upstream documents this explicitly: stateful session routing and
			// session affinity require non-static, selector-based targets. Measured with a
			// static target and 2 replicas: connect succeeded and the next call failed with
			// "no valid session ID provided".
			//
			// The protocol comes from the Service's appProtocol (agentgateway.dev/mcp) in
			// this form, so parameter.mcpProtocol only applies to the static fallback.
			spec: {
				mcp: {
					targets: [{
						name: context.name + "-target"
						selector: services: matchLabels: "agentgateway.dev/target": context.name
					}]
					if parameter.sessionAffinity {
						sessionRouting: "Stateful"
					}
					if !parameter.sessionAffinity {
						sessionRouting: "Stateless"
					}
				}
			}
		}

		// HTTPRoute — registers the MCP server with the gateway at /mcp/<name>.
		if parameter.registerWithGateway {
			gatewayRoute: {
				apiVersion: "gateway.networking.k8s.io/v1"
				kind:       "HTTPRoute"
				metadata: {
					name:      context.name
					namespace: context.namespace
					labels: "app.kubernetes.io/name": context.name
				}
				spec: {
					parentRefs: [{
						name:      "agentgateway-proxy"
						namespace: parameter.gatewayNamespace
					}]
					rules: [{
						matches: [{
							path: {
								type:  "PathPrefix"
								value: "/mcp/" + context.name
							}
						}]
						backendRefs: [{
							group: "agentgateway.dev"
							kind:  "AgentgatewayBackend"
							name:  context.name + "-backend"
						}]
					}]
				}
			}
		}

		// Optional: only these agents may call this server.
		//
		// `traffic.authorization` on this server's HTTPRoute with action Require. The CRD says
		// authorization rules from different policies "are merged": Allow rules are ORed, so
		// an Allow here would be ORed with the Gateway's own Allow (any authenticated caller)
		// and restrict nothing (verified live). Require rules must ALL match, so this narrows.
		// The platform's mcpAccess grant (agent-gateway chart) is also a Require on this
		// route; with both set, a caller must be in BOTH lists. So mcpAccess can only narrow
		// this list: if it is set, the platform cannot add an agent that is not in it.
		//
		// Matches the agent's ServiceAccount subject, so it needs agents to present their own
		// identity (the platform default, global.agentIdentity.propagateCallerToken "false").
		// It need not check the issuer: being a Require, it ANDs with the Gateway rule
		// (agent-gateway jwt-policy.yaml), which accepts a ServiceAccount-shaped `sub` only
		// from the cluster's OIDC issuer.
		if parameter.registerWithGateway && len(_agentSubjects) > 0 {
			agentAccessPolicy: {
				apiVersion: "agentgateway.dev/v1alpha1"
				kind:       "AgentgatewayPolicy"
				metadata: {
					name:      context.name + "-allowed-agents"
					namespace: context.namespace
					labels: "app.kubernetes.io/name": context.name
				}
				spec: {
					targetRefs: [{
						group: "gateway.networking.k8s.io"
						kind:  "HTTPRoute"
						name:  context.name
					}]
					traffic: authorization: {
						action: "Require"
						// ONE expression listing every agent; one per agent would be ANDed.
						policy: matchExpressions: ["jwt.sub in [" + strings.Join(_agentSubjects, ", ") + "]"]
					}
				}
			}
		}

		// Optional: AgentgatewayPolicy for tool-level authorization (CEL).
		if len(parameter.authPolicy.matchExpressions) > 0 {
			toolAccessPolicy: {
				apiVersion: "agentgateway.dev/v1alpha1"
				kind:       "AgentgatewayPolicy"
				metadata: {
					name:      context.name + "-tool-access"
					namespace: context.namespace
					labels: "app.kubernetes.io/name": context.name
				}
				spec: {
					targetRefs: [{
						group: "agentgateway.dev"
						kind:  "AgentgatewayBackend"
						name:  context.name + "-backend"
					}]
					backend: mcp: authorization: {
						action: parameter.authPolicy.action
						policy: matchExpressions: parameter.authPolicy.matchExpressions
					}
				}
			}
		}
	}

	parameter: {
		// +usage=Container image
		image: string
		// +usage=Human-readable description (annotation only)
		description?: string
		// +usage=Number of replicas. OMIT this to let an autoscaler (hpa/cpuscaler
		// trait) own replicas: when set, KubeVela keeps reconciling it and would fight
		// the HPA. Omitted leaves the field off the Rollout, which Argo treats as 1.
		// Only safe to autoscale if the server holds no pod-local session state, or if
		// the gateway provides session affinity.
		replicas?: int
		// +usage=Pin each MCP session to one backend pod (sessionRouting: Stateful).
		// ON by default, because an MCP session is stateful by specification and most
		// servers keep per-session state in memory. Turn it off ONLY for a server that
		// is genuinely stateless, where every request carries its full context; that
		// lets requests spread across all pods instead of following a session.
		sessionAffinity: *true | bool
		// +usage=Container port the MCP server listens on (FastMCP default 8000)
		port: *8000 | int
		// +usage=HTTP path on the server pod that the gateway calls (not the public route:
		// clients still reach the server through the gateway at /mcp/<name>). Must start
		// with "/". Default "/mcp". Use "/mcp/" for servers that redirect /mcp to /mcp/
		// (Starlette Mount-based FastMCP); the gateway does not follow that redirect.
		// SSE servers usually need "/sse". Set as the agentgateway.dev/mcp-path annotation
		// on the stable Service, which the gateway reads.
		mcpPath: *"/mcp" | =~"^/"
		// +usage=Service port exposed by the stable/preview Services
		servicePort: *80 | int
		// +usage=Optional container command override
		command?: [...string]
		// +usage=Optional container args
		args?: [...string]
		// +usage=Environment variables
		env: *[] | [...{
			name:  string
			value: string
		}]
		// +usage=HTTP path for the liveness probe; if unset, a TCP socket probe is used.
		// Liveness should report only that the process is serving, never that a
		// dependency is reachable, or a slow/failing dependency causes restart loops.
		healthPath?: string
		// +usage=HTTP path for the readiness probe; defaults to healthPath. Set this
		// separately when the server needs slow startup work (e.g. an AWS call that
		// can fail for minutes while IAM propagates) before it can serve: liveness on
		// a path that is up immediately, readiness on one that gates traffic.
		readinessPath?: string
		// +usage=Blue-green auto-promotion
		autoPromotionEnabled:   *true | bool
		autoPromotionSeconds?:  int
		scaleDownDelaySeconds?: int
		// +usage=MCP transport protocol advertised to AgentGateway
		mcpProtocol: *"StreamableHTTP" | "SSE"
		// +usage=Register an HTTPRoute on the gateway at /mcp/<name>
		registerWithGateway: *true | bool
		// +usage=Namespace of the agentgateway-proxy Gateway
		gatewayNamespace: *"agentgateway-system" | string
		// +usage=Pod hardening for the Rollout. If the image has no USER, set a nonzero runAsUser with runAsNonRoot.
		podSecurityContext?: close({
			runAsNonRoot?: true
			runAsUser?: int & >0
			seccompProfile?: close({type: "RuntimeDefault"})
		})
		// +usage=Hardening for the MCP container only. With readOnlyRootFilesystem, mount a writable volume at /tmp if the server needs to write there.
		containerSecurityContext?: close({
			allowPrivilegeEscalation?: false
			capabilities?: close({drop: [...string]})
			readOnlyRootFilesystem?: true
			runAsNonRoot?: true
			runAsUser?: int & >0
			seccompProfile?: close({type: "RuntimeDefault"})
		})
		// +usage=Resource requests/limits
		resources?: {
			requests?: {
				cpu?:    string
				memory?: string
			}
			limits?: {
				cpu?:    string
				memory?: string
			}
		}
		// +usage=Agents allowed to call this server, e.g. ["oap-assistant-a", "other-ns/agent-b"]. Empty (default) allows every agent. The platform can restrict further with mcpAccess in the agent-gateway chart; a caller must then be in both lists, so once this is set the platform can only narrow it, not add agents.
		allowedAgents: *[] | [...string]
		// +usage=Tool-level authorization policy (CEL-based)
		// Concrete with defaults, not optional: with `authPolicy?:`, an Application that
		// omits it and uses the aws-service-identity trait is rejected with "cannot
		// reference optional field: authPolicy" (issue #61, fixed in #62). The policy is
		// still emitted only when matchExpressions is non-empty.
		authPolicy: {
			// Write rules on identity fields only: mcp.tool.name, and the prompt or resource
			// name. The expressions run before the call is processed, so request payload
			// fields such as mcp.tool.arguments are not available to them. A rule that
			// reads an argument never matches: under Deny the call is allowed (the rule
			// fails open), and under Allow or Require every call is denied. To decide on
			// arguments, use an ExtMCP processor, which is handed the request params.
			// The CRD enum is Allow | Deny | Require. Prefer Allow or Require: the CRD
			// warns "Deny is not recommended because expression failures fail to deny",
			// i.e. a CEL evaluation error in a Deny rule fails OPEN.
			action:           *"Allow" | "Deny" | "Require"
			matchExpressions: *[] | [...string]
		}
	}
}
