CREATE FUNCTION public.sixnet_append_only() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION '% is append-only', TG_TABLE_NAME;
END;
$$;

CREATE TABLE public.derp_revocations (
    seq bigint NOT NULL,
    node_key text NOT NULL,
    node_id uuid NOT NULL,
    policy_revision bigint NOT NULL,
    revoked_at timestamp without time zone NOT NULL,
    reason text NOT NULL,
    inserted_at timestamp without time zone NOT NULL,
    CONSTRAINT derp_revocations_reason CHECK ((reason = ANY (ARRAY['node_revoked'::text, 'key_rotated'::text, 'key_expired'::text])))
);

CREATE SEQUENCE public.derp_revocations_seq_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;

ALTER SEQUENCE public.derp_revocations_seq_seq OWNED BY public.derp_revocations.seq;

CREATE TABLE public.egress_facts (
    id uuid DEFAULT uuidv7() NOT NULL,
    organization_id uuid NOT NULL,
    relay_node_id uuid,
    source_node_id uuid,
    case_runtime_id uuid,
    service_id uuid,
    kind character varying(255) NOT NULL,
    admit_fact_id uuid,
    source_address inet,
    host character varying(255),
    port integer,
    decision character varying(255),
    reason character varying(255),
    resolved_addresses inet[],
    bytes_to_host bigint,
    bytes_from_host bigint,
    close_reason character varying(255),
    inserted_at timestamp without time zone NOT NULL,
    CONSTRAINT egress_facts_decision CHECK (((decision IS NULL) OR ((decision)::text = ANY ((ARRAY['admit'::character varying, 'refuse'::character varying])::text[])))),
    CONSTRAINT egress_facts_kind CHECK (((kind)::text = ANY ((ARRAY['admit'::character varying, 'closed'::character varying])::text[]))),
    CONSTRAINT egress_facts_shape CHECK (((((kind)::text = 'admit'::text) AND (decision IS NOT NULL) AND (host IS NOT NULL) AND (port IS NOT NULL) AND (admit_fact_id IS NULL)) OR (((kind)::text = 'closed'::text) AND (decision IS NULL) AND (admit_fact_id IS NOT NULL))))
);

CREATE TABLE public.enrollment_events (
    id uuid DEFAULT uuidv7() NOT NULL,
    enrollment_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    seq integer NOT NULL,
    org_seq bigint NOT NULL,
    kind character varying(255) NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    actor_principal jsonb,
    actor_kind character varying(255),
    actor_subject_id character varying(255),
    correlation_id uuid,
    causation_id uuid,
    occurred_at timestamp without time zone NOT NULL,
    inserted_at timestamp without time zone NOT NULL
);

CREATE TABLE public.enrollment_material (
    id uuid DEFAULT uuidv7() NOT NULL,
    enrollment_id uuid NOT NULL,
    ciphertext bytea NOT NULL,
    expires_at timestamp without time zone NOT NULL,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL
);

CREATE TABLE public.enrollments (
    id uuid DEFAULT uuidv7() NOT NULL,
    organization_id uuid NOT NULL,
    machine_id uuid,
    user_id uuid,
    case_runtime_id uuid,
    preauth_key_id character varying(255),
    preauth_expires_at timestamp without time zone,
    nonce_hash character varying(255) NOT NULL,
    state character varying(255) DEFAULT 'minting'::character varying NOT NULL,
    reason text,
    node_id uuid,
    node_key character varying(255),
    machine_key character varying(255),
    head_node_id character varying(255),
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL,
    machine_label character varying(255),
    computer_id uuid,
    CONSTRAINT enrollments_exactly_one_subject CHECK ((((((machine_id IS NOT NULL))::integer + ((user_id IS NOT NULL))::integer) + ((case_runtime_id IS NOT NULL))::integer) = 1))
);

CREATE TABLE public.node_config_revisions (
    id uuid DEFAULT uuidv7() NOT NULL,
    node_id uuid NOT NULL,
    revision integer NOT NULL,
    renderer_version integer NOT NULL,
    rendered jsonb NOT NULL,
    at timestamp without time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.node_events (
    id uuid DEFAULT uuidv7() NOT NULL,
    node_id uuid NOT NULL,
    seq integer NOT NULL,
    kind character varying(255) NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    actor_principal jsonb,
    actor_kind character varying(255),
    actor_subject_id character varying(255),
    correlation_id uuid,
    causation_id uuid,
    occurred_at timestamp without time zone NOT NULL,
    inserted_at timestamp without time zone NOT NULL
);

CREATE TABLE public.node_grant_events (
    id uuid DEFAULT uuidv7() NOT NULL,
    node_grant_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    seq integer NOT NULL,
    org_seq bigint NOT NULL,
    kind character varying(255) NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    actor_principal jsonb,
    actor_kind character varying(255),
    actor_subject_id character varying(255),
    correlation_id uuid,
    causation_id uuid,
    occurred_at timestamp without time zone NOT NULL,
    inserted_at timestamp without time zone NOT NULL
);

CREATE TABLE public.node_grant_slots (
    organization_id uuid NOT NULL,
    host_index bigint NOT NULL,
    node_id uuid,
    inserted_at timestamp without time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.node_grants (
    id uuid DEFAULT uuidv7() NOT NULL,
    node_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    host_index bigint NOT NULL,
    dns_label character varying(255) NOT NULL,
    status character varying(255) DEFAULT 'active'::character varying NOT NULL,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL
);

CREATE TABLE public.node_keys (
    id uuid DEFAULT uuidv7() NOT NULL,
    node_id uuid NOT NULL,
    node_key character varying(255) NOT NULL,
    active_from timestamp without time zone NOT NULL,
    active_until timestamp without time zone,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL
);

CREATE TABLE public.node_presence (
    id uuid DEFAULT uuidv7() NOT NULL,
    node_id uuid NOT NULL,
    last_seen_at timestamp without time zone NOT NULL,
    version character varying(255),
    capver integer,
    endpoint character varying(255),
    relayed boolean,
    addresses character varying(255)[] DEFAULT ARRAY[]::character varying[] NOT NULL,
    services jsonb DEFAULT '[]'::jsonb NOT NULL,
    last_probe_at timestamp without time zone,
    last_probe_ok boolean,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL,
    network_report_version integer,
    network_reported_at timestamp without time zone,
    home_derp character varying(255),
    peer_paths jsonb DEFAULT '[]'::jsonb NOT NULL,
    local_addresses jsonb DEFAULT '[]'::jsonb NOT NULL
);

CREATE TABLE public.node_service_events (
    id uuid DEFAULT uuidv7() NOT NULL,
    node_service_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    seq integer NOT NULL,
    org_seq bigint NOT NULL,
    kind character varying(255) NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    actor_principal jsonb,
    actor_kind character varying(255),
    actor_subject_id character varying(255),
    correlation_id uuid,
    causation_id uuid,
    occurred_at timestamp without time zone NOT NULL,
    inserted_at timestamp without time zone NOT NULL
);

CREATE TABLE public.node_services (
    id uuid DEFAULT uuidv7() NOT NULL,
    node_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    kind character varying(255) NOT NULL,
    port integer NOT NULL,
    destination character varying(255),
    status character varying(255) DEFAULT 'declared'::character varying NOT NULL,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL,
    desk_machine_id uuid,
    CONSTRAINT node_services_port_range CHECK (((port >= 1) AND (port <= 65535)))
);

CREATE TABLE public.nodes (
    id uuid DEFAULT uuidv7() NOT NULL,
    name character varying(255) NOT NULL,
    machine_id uuid,
    user_id uuid,
    case_runtime_id uuid,
    head_node_id character varying(255),
    node_credential_hash character varying(255),
    status character varying(255) DEFAULT 'active'::character varying NOT NULL,
    version character varying(255),
    last_update_failure jsonb,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL,
    CONSTRAINT nodes_exactly_one_owner CHECK ((((((machine_id IS NOT NULL))::integer + ((user_id IS NOT NULL))::integer) + ((case_runtime_id IS NOT NULL))::integer) = 1))
);

CREATE TABLE public.org_egress (
    id uuid DEFAULT uuidv7() NOT NULL,
    organization_id uuid NOT NULL,
    selected_service_id uuid,
    allowed_hosts character varying(255)[] DEFAULT ARRAY[]::character varying[] NOT NULL,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL
);

CREATE TABLE public.org_egress_events (
    id uuid DEFAULT uuidv7() NOT NULL,
    organization_id uuid NOT NULL,
    seq integer NOT NULL,
    org_seq bigint NOT NULL,
    kind character varying(255) NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    actor_principal jsonb,
    actor_kind character varying(255),
    actor_subject_id character varying(255),
    correlation_id uuid,
    causation_id uuid,
    occurred_at timestamp without time zone NOT NULL,
    inserted_at timestamp without time zone NOT NULL
);

CREATE TABLE public.overlay_ca_keys (
    id uuid DEFAULT uuidv7() NOT NULL,
    label character varying(255) NOT NULL,
    certificate_pem text NOT NULL,
    encrypted_private_key bytea NOT NULL,
    not_before timestamp without time zone NOT NULL,
    not_after timestamp without time zone NOT NULL,
    retired_at timestamp without time zone,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL
);

CREATE TABLE public.overlay_changes (
    seq bigint NOT NULL,
    node_id uuid NOT NULL,
    world_revision integer NOT NULL,
    at timestamp without time zone DEFAULT now() NOT NULL,
    kind character varying(255) DEFAULT 'world'::character varying NOT NULL,
    CONSTRAINT overlay_changes_kind CHECK (((kind)::text = ANY ((ARRAY['world'::character varying, 'removed'::character varying])::text[])))
);

CREATE TABLE public.overlay_head_cursors (
    id uuid DEFAULT uuidv7() NOT NULL,
    head_id character varying(255) NOT NULL,
    acked_seq bigint DEFAULT 0 NOT NULL,
    served_at timestamp without time zone,
    paused_until timestamp without time zone,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL
);

CREATE TABLE public.overlay_prefixes (
    index integer NOT NULL,
    organization_id uuid,
    inserted_at timestamp without time zone NOT NULL
);

CREATE TABLE public.overlay_render_marks (
    node_id uuid NOT NULL,
    rendered_at timestamp without time zone NOT NULL,
    outcome character varying(255) NOT NULL
);

CREATE TABLE public.overlay_traffic (
    id uuid DEFAULT uuidv7() NOT NULL,
    organization_id uuid NOT NULL,
    bucket_start timestamp without time zone NOT NULL,
    bucket_seconds integer NOT NULL,
    reporter_node_id uuid NOT NULL,
    peer_node_id uuid,
    peer_address character varying(255) NOT NULL,
    rx_bytes bigint DEFAULT 0 NOT NULL,
    tx_bytes bigint DEFAULT 0 NOT NULL,
    seconds_seen integer DEFAULT 0 NOT NULL,
    last_handshake_at timestamp without time zone,
    CONSTRAINT overlay_traffic_bucket_seconds CHECK ((bucket_seconds = ANY (ARRAY[60, 3600])))
);

CREATE TABLE public.overlay_traffic_coverage (
    id uuid DEFAULT uuidv7() NOT NULL,
    reporter_node_id uuid NOT NULL,
    bucket_start timestamp without time zone NOT NULL,
    bucket_seconds integer NOT NULL,
    seconds_seen integer DEFAULT 0 NOT NULL,
    CONSTRAINT overlay_traffic_coverage_bucket_seconds CHECK ((bucket_seconds = ANY (ARRAY[60, 3600])))
);

CREATE TABLE public.reach_grant_events (
    id uuid DEFAULT uuidv7() NOT NULL,
    reach_grant_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    seq integer NOT NULL,
    org_seq bigint NOT NULL,
    kind character varying(255) NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    actor_principal jsonb,
    actor_kind character varying(255),
    actor_subject_id character varying(255),
    correlation_id uuid,
    causation_id uuid,
    occurred_at timestamp without time zone NOT NULL,
    inserted_at timestamp without time zone NOT NULL
);

CREATE TABLE public.reach_grants (
    id uuid DEFAULT uuidv7() NOT NULL,
    grantee_node_id uuid NOT NULL,
    service_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    status character varying(255) DEFAULT 'active'::character varying NOT NULL,
    basis character varying(255) NOT NULL,
    basis_ref uuid,
    expires_at timestamp without time zone,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL,
    CONSTRAINT reach_grants_expiry_unless_unbounded CHECK ((((basis)::text = ANY ((ARRAY['platform_default'::character varying, 'same_owner'::character varying, 'machine_operator'::character varying])::text[])) OR (expires_at IS NOT NULL)))
);

CREATE TABLE public.reach_refusal_mutes (
    id uuid DEFAULT uuidv7() NOT NULL,
    user_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    source_node_id uuid NOT NULL,
    destination_node_id uuid NOT NULL,
    protocol character varying(255) NOT NULL,
    port integer NOT NULL,
    inserted_at timestamp without time zone NOT NULL,
    CONSTRAINT reach_refusal_mutes_port CHECK (((port >= 1) AND (port <= 65535))),
    CONSTRAINT reach_refusal_mutes_protocol CHECK (((protocol)::text = 'tcp'::text))
);

CREATE TABLE public.reach_refusals (
    id uuid DEFAULT uuidv7() NOT NULL,
    organization_id uuid NOT NULL,
    reporter_node_id uuid,
    source_node_id uuid,
    destination_node_id uuid,
    side character varying(255) NOT NULL,
    source_address inet NOT NULL,
    destination_address inet NOT NULL,
    protocol character varying(255) NOT NULL,
    port integer NOT NULL,
    count integer NOT NULL,
    first_seen_at timestamp without time zone NOT NULL,
    last_seen_at timestamp without time zone NOT NULL,
    reason character varying(255) NOT NULL,
    inserted_at timestamp without time zone NOT NULL,
    CONSTRAINT reach_refusals_count CHECK ((count >= 1)),
    CONSTRAINT reach_refusals_port CHECK (((port >= 1) AND (port <= 65535))),
    CONSTRAINT reach_refusals_protocol CHECK (((protocol)::text = 'tcp'::text)),
    CONSTRAINT reach_refusals_reason CHECK (((reason)::text = ANY ((ARRAY['no_grant'::character varying, 'port_not_declared'::character varying, 'grant_expired'::character varying, 'stale_filter'::character varying])::text[]))),
    CONSTRAINT reach_refusals_seen_in_order CHECK ((last_seen_at >= first_seen_at)),
    CONSTRAINT reach_refusals_side CHECK (((side)::text = ANY ((ARRAY['destination'::character varying, 'source'::character varying])::text[])))
);

CREATE TABLE public.runtime_tokens (
    id uuid DEFAULT uuidv7() NOT NULL,
    jti character varying(255) NOT NULL,
    node_id uuid NOT NULL,
    enrollment_id uuid,
    case_runtime_id uuid,
    issued_at timestamp without time zone NOT NULL,
    revoked_at timestamp without time zone,
    inserted_at timestamp without time zone NOT NULL,
    updated_at timestamp without time zone NOT NULL
);

CREATE TABLE public.world_revisions (
    id uuid DEFAULT uuidv7() NOT NULL,
    node_id uuid NOT NULL,
    revision integer NOT NULL,
    renderer_version integer NOT NULL,
    rendered jsonb NOT NULL,
    at timestamp without time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.derp_revocations ALTER COLUMN seq SET DEFAULT nextval('public.derp_revocations_seq_seq'::regclass);

ALTER TABLE ONLY public.derp_revocations
    ADD CONSTRAINT derp_revocations_pkey PRIMARY KEY (seq);

ALTER TABLE ONLY public.egress_facts
    ADD CONSTRAINT egress_facts_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.enrollment_events
    ADD CONSTRAINT enrollment_events_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.enrollment_material
    ADD CONSTRAINT enrollment_material_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.enrollments
    ADD CONSTRAINT enrollments_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.node_config_revisions
    ADD CONSTRAINT node_config_revisions_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.node_events
    ADD CONSTRAINT node_events_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.node_grant_events
    ADD CONSTRAINT node_grant_events_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.node_grant_slots
    ADD CONSTRAINT node_grant_slots_pkey PRIMARY KEY (organization_id, host_index);

ALTER TABLE ONLY public.node_grants
    ADD CONSTRAINT node_grants_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.node_keys
    ADD CONSTRAINT node_keys_no_overlapping_intervals EXCLUDE USING gist (node_id WITH =, tsrange(active_from, active_until) WITH &&);

ALTER TABLE ONLY public.node_keys
    ADD CONSTRAINT node_keys_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.node_presence
    ADD CONSTRAINT node_presence_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.node_service_events
    ADD CONSTRAINT node_service_events_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.node_services
    ADD CONSTRAINT node_services_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.nodes
    ADD CONSTRAINT nodes_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.org_egress_events
    ADD CONSTRAINT org_egress_events_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.org_egress
    ADD CONSTRAINT org_egress_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.overlay_ca_keys
    ADD CONSTRAINT overlay_ca_keys_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.overlay_changes
    ADD CONSTRAINT overlay_changes_pkey PRIMARY KEY (seq);

ALTER TABLE ONLY public.overlay_head_cursors
    ADD CONSTRAINT overlay_head_cursors_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.overlay_prefixes
    ADD CONSTRAINT overlay_prefixes_pkey PRIMARY KEY (index);

ALTER TABLE ONLY public.overlay_render_marks
    ADD CONSTRAINT overlay_render_marks_pkey PRIMARY KEY (node_id);

ALTER TABLE ONLY public.overlay_traffic_coverage
    ADD CONSTRAINT overlay_traffic_coverage_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.overlay_traffic
    ADD CONSTRAINT overlay_traffic_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.reach_grant_events
    ADD CONSTRAINT reach_grant_events_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.reach_grants
    ADD CONSTRAINT reach_grants_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.reach_refusal_mutes
    ADD CONSTRAINT reach_refusal_mutes_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.reach_refusals
    ADD CONSTRAINT reach_refusals_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.runtime_tokens
    ADD CONSTRAINT runtime_tokens_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.world_revisions
    ADD CONSTRAINT world_revisions_pkey PRIMARY KEY (id);

CREATE INDEX derp_revocations_node_id_index ON public.derp_revocations USING btree (node_id);

CREATE UNIQUE INDEX derp_revocations_node_key_index ON public.derp_revocations USING btree (node_key);

CREATE INDEX egress_facts_case_runtime_id_inserted_at_index ON public.egress_facts USING btree (case_runtime_id, inserted_at);

CREATE UNIQUE INDEX egress_facts_one_close_per_admit ON public.egress_facts USING btree (admit_fact_id) WHERE ((kind)::text = 'closed'::text);

CREATE INDEX egress_facts_organization_id_inserted_at_index ON public.egress_facts USING btree (organization_id, inserted_at);

CREATE UNIQUE INDEX enrollment_events_enrollment_id_seq_index ON public.enrollment_events USING btree (enrollment_id, seq);

CREATE UNIQUE INDEX enrollment_events_organization_id_org_seq_index ON public.enrollment_events USING btree (organization_id, org_seq);

CREATE UNIQUE INDEX enrollment_material_enrollment_id_index ON public.enrollment_material USING btree (enrollment_id);

CREATE INDEX enrollment_material_expires_at_index ON public.enrollment_material USING btree (expires_at);

CREATE INDEX enrollments_issued_sweep_index ON public.enrollments USING btree (preauth_expires_at) WHERE ((state)::text = 'issued'::text);

CREATE INDEX enrollments_minting_sweep_index ON public.enrollments USING btree (inserted_at) WHERE ((state)::text = 'minting'::text);

CREATE INDEX enrollments_node_id_index ON public.enrollments USING btree (node_id);

CREATE UNIQUE INDEX enrollments_nonce_hash_index ON public.enrollments USING btree (nonce_hash);

CREATE UNIQUE INDEX enrollments_one_live_per_runtime ON public.enrollments USING btree (case_runtime_id) WHERE ((case_runtime_id IS NOT NULL) AND ((state)::text = ANY ((ARRAY['minting'::character varying, 'issued'::character varying])::text[])));

CREATE UNIQUE INDEX enrollments_one_per_node ON public.enrollments USING btree (node_id) WHERE (node_id IS NOT NULL);

CREATE INDEX enrollments_organization_id_index ON public.enrollments USING btree (organization_id);

CREATE UNIQUE INDEX enrollments_preauth_key_id_index ON public.enrollments USING btree (preauth_key_id) WHERE (preauth_key_id IS NOT NULL);

CREATE INDEX enrollments_state_index ON public.enrollments USING btree (state);

CREATE INDEX node_config_revisions_at_index ON public.node_config_revisions USING btree (at);

CREATE INDEX "node_config_revisions_node_id_revision_DESC_index" ON public.node_config_revisions USING btree (node_id, revision DESC);

CREATE UNIQUE INDEX node_config_revisions_node_id_revision_index ON public.node_config_revisions USING btree (node_id, revision);

CREATE INDEX node_events_inserted_at_index ON public.node_events USING btree (inserted_at);

CREATE UNIQUE INDEX node_events_node_id_seq_index ON public.node_events USING btree (node_id, seq);

CREATE INDEX node_grant_events_inserted_at_index ON public.node_grant_events USING btree (inserted_at);

CREATE UNIQUE INDEX node_grant_events_node_grant_id_seq_index ON public.node_grant_events USING btree (node_grant_id, seq);

CREATE UNIQUE INDEX node_grant_events_organization_id_org_seq_index ON public.node_grant_events USING btree (organization_id, org_seq);

CREATE INDEX node_grant_slots_node_id_index ON public.node_grant_slots USING btree (node_id);

CREATE UNIQUE INDEX node_grants_node_id_organization_id_index ON public.node_grants USING btree (node_id, organization_id);

CREATE UNIQUE INDEX node_grants_organization_id_dns_label_index ON public.node_grants USING btree (organization_id, dns_label);

CREATE UNIQUE INDEX node_grants_organization_id_host_index_index ON public.node_grants USING btree (organization_id, host_index);

CREATE UNIQUE INDEX node_keys_node_key_index ON public.node_keys USING btree (node_key);

CREATE UNIQUE INDEX node_presence_node_id_index ON public.node_presence USING btree (node_id);

CREATE INDEX node_service_events_inserted_at_index ON public.node_service_events USING btree (inserted_at);

CREATE UNIQUE INDEX node_service_events_node_service_id_seq_index ON public.node_service_events USING btree (node_service_id, seq);

CREATE UNIQUE INDEX node_service_events_organization_id_org_seq_index ON public.node_service_events USING btree (organization_id, org_seq);

CREATE UNIQUE INDEX node_services_id_organization_id_index ON public.node_services USING btree (id, organization_id);

CREATE UNIQUE INDEX node_services_node_id_organization_id_port_index ON public.node_services USING btree (node_id, organization_id, port);

CREATE UNIQUE INDEX node_services_one_gateway_per_org ON public.node_services USING btree (organization_id) WHERE (((kind)::text = 'gateway'::text) AND ((status)::text <> 'removed'::text));

CREATE INDEX node_services_organization_id_kind_index ON public.node_services USING btree (organization_id, kind);

CREATE INDEX nodes_case_runtime_id_index ON public.nodes USING btree (case_runtime_id);

CREATE UNIQUE INDEX nodes_head_node_id_index ON public.nodes USING btree (head_node_id) WHERE (head_node_id IS NOT NULL);

CREATE INDEX nodes_machine_id_index ON public.nodes USING btree (machine_id);

CREATE INDEX nodes_status_index ON public.nodes USING btree (status);

CREATE INDEX nodes_user_id_index ON public.nodes USING btree (user_id);

CREATE INDEX org_egress_events_inserted_at_index ON public.org_egress_events USING btree (inserted_at);

CREATE UNIQUE INDEX org_egress_events_organization_id_org_seq_index ON public.org_egress_events USING btree (organization_id, org_seq);

CREATE UNIQUE INDEX org_egress_events_organization_id_seq_index ON public.org_egress_events USING btree (organization_id, seq);

CREATE UNIQUE INDEX org_egress_organization_id_index ON public.org_egress USING btree (organization_id);

CREATE UNIQUE INDEX overlay_ca_keys_label_index ON public.overlay_ca_keys USING btree (label) WHERE (retired_at IS NULL);

CREATE INDEX overlay_changes_at_index ON public.overlay_changes USING btree (at);

CREATE INDEX "overlay_changes_node_id_seq_DESC_index" ON public.overlay_changes USING btree (node_id, seq DESC);

CREATE UNIQUE INDEX overlay_head_cursors_head_id_index ON public.overlay_head_cursors USING btree (head_id);

CREATE INDEX overlay_prefixes_organization_id_index ON public.overlay_prefixes USING btree (organization_id);

CREATE UNIQUE INDEX overlay_traffic_bucket_key ON public.overlay_traffic USING btree (organization_id, bucket_seconds, bucket_start, reporter_node_id, peer_address);

CREATE INDEX overlay_traffic_bucket_seconds_bucket_start_index ON public.overlay_traffic USING btree (bucket_seconds, bucket_start);

CREATE UNIQUE INDEX overlay_traffic_coverage_bucket_key ON public.overlay_traffic_coverage USING btree (reporter_node_id, bucket_seconds, bucket_start);

CREATE INDEX overlay_traffic_coverage_bucket_seconds_bucket_start_index ON public.overlay_traffic_coverage USING btree (bucket_seconds, bucket_start);

CREATE INDEX overlay_traffic_peer_node_id_index ON public.overlay_traffic USING btree (peer_node_id);

CREATE INDEX overlay_traffic_reporter_node_id_index ON public.overlay_traffic USING btree (reporter_node_id);

CREATE INDEX reach_grant_events_inserted_at_index ON public.reach_grant_events USING btree (inserted_at);

CREATE UNIQUE INDEX reach_grant_events_organization_id_org_seq_index ON public.reach_grant_events USING btree (organization_id, org_seq);

CREATE UNIQUE INDEX reach_grant_events_reach_grant_id_seq_index ON public.reach_grant_events USING btree (reach_grant_id, seq);

CREATE INDEX reach_grants_expires_at_index ON public.reach_grants USING btree (expires_at) WHERE (expires_at IS NOT NULL);

CREATE UNIQUE INDEX reach_grants_grantee_node_id_service_id_index ON public.reach_grants USING btree (grantee_node_id, service_id);

CREATE INDEX reach_grants_organization_id_status_index ON public.reach_grants USING btree (organization_id, status);

CREATE INDEX reach_grants_service_id_index ON public.reach_grants USING btree (service_id);

CREATE UNIQUE INDEX reach_refusal_mutes_one_per_edge ON public.reach_refusal_mutes USING btree (user_id, organization_id, source_node_id, destination_node_id, protocol, port);

CREATE INDEX reach_refusals_inserted_at_index ON public.reach_refusals USING btree (inserted_at);

CREATE INDEX reach_refusals_organization_id_source_node_id_destination_node_ ON public.reach_refusals USING btree (organization_id, source_node_id, destination_node_id, protocol, port, last_seen_at);

CREATE INDEX runtime_tokens_enrollment_id_index ON public.runtime_tokens USING btree (enrollment_id);

CREATE UNIQUE INDEX runtime_tokens_jti_index ON public.runtime_tokens USING btree (jti);

CREATE INDEX runtime_tokens_node_id_index ON public.runtime_tokens USING btree (node_id);

CREATE INDEX world_revisions_at_index ON public.world_revisions USING btree (at);

CREATE INDEX "world_revisions_node_id_revision_DESC_index" ON public.world_revisions USING btree (node_id, revision DESC);

CREATE UNIQUE INDEX world_revisions_node_id_revision_index ON public.world_revisions USING btree (node_id, revision);

CREATE TRIGGER egress_facts_append_only BEFORE DELETE OR UPDATE ON public.egress_facts FOR EACH ROW WHEN ((pg_trigger_depth() = 0)) EXECUTE FUNCTION public.sixnet_append_only();

CREATE TRIGGER enrollment_events_append_only BEFORE DELETE OR UPDATE ON public.enrollment_events FOR EACH ROW WHEN ((pg_trigger_depth() = 0)) EXECUTE FUNCTION public.sixnet_append_only();

CREATE TRIGGER node_events_append_only BEFORE DELETE OR UPDATE ON public.node_events FOR EACH ROW WHEN ((pg_trigger_depth() = 0)) EXECUTE FUNCTION public.sixnet_append_only();

CREATE TRIGGER node_grant_events_append_only BEFORE DELETE OR UPDATE ON public.node_grant_events FOR EACH ROW WHEN ((pg_trigger_depth() = 0)) EXECUTE FUNCTION public.sixnet_append_only();

CREATE TRIGGER node_service_events_append_only BEFORE DELETE OR UPDATE ON public.node_service_events FOR EACH ROW WHEN ((pg_trigger_depth() = 0)) EXECUTE FUNCTION public.sixnet_append_only();

CREATE TRIGGER org_egress_events_append_only BEFORE DELETE OR UPDATE ON public.org_egress_events FOR EACH ROW WHEN ((pg_trigger_depth() = 0)) EXECUTE FUNCTION public.sixnet_append_only();

CREATE TRIGGER reach_grant_events_append_only BEFORE DELETE OR UPDATE ON public.reach_grant_events FOR EACH ROW WHEN ((pg_trigger_depth() = 0)) EXECUTE FUNCTION public.sixnet_append_only();

CREATE TRIGGER reach_refusals_append_only BEFORE UPDATE ON public.reach_refusals FOR EACH ROW WHEN ((pg_trigger_depth() = 0)) EXECUTE FUNCTION public.sixnet_append_only();

ALTER TABLE ONLY public.egress_facts
    ADD CONSTRAINT egress_facts_admit_fact_id_fkey FOREIGN KEY (admit_fact_id) REFERENCES public.egress_facts(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.egress_facts
    ADD CONSTRAINT egress_facts_case_runtime_id_fkey FOREIGN KEY (case_runtime_id) REFERENCES public.subjects(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.egress_facts
    ADD CONSTRAINT egress_facts_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.egress_facts
    ADD CONSTRAINT egress_facts_relay_node_id_fkey FOREIGN KEY (relay_node_id) REFERENCES public.nodes(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.egress_facts
    ADD CONSTRAINT egress_facts_service_id_fkey FOREIGN KEY (service_id) REFERENCES public.node_services(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.egress_facts
    ADD CONSTRAINT egress_facts_source_node_id_fkey FOREIGN KEY (source_node_id) REFERENCES public.nodes(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.enrollment_events
    ADD CONSTRAINT enrollment_events_enrollment_id_fkey FOREIGN KEY (enrollment_id) REFERENCES public.enrollments(id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE ONLY public.enrollment_events
    ADD CONSTRAINT enrollment_events_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.enrollment_material
    ADD CONSTRAINT enrollment_material_enrollment_id_fkey FOREIGN KEY (enrollment_id) REFERENCES public.enrollments(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.enrollments
    ADD CONSTRAINT enrollments_case_runtime_id_fkey FOREIGN KEY (case_runtime_id) REFERENCES public.subjects(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.enrollments
    ADD CONSTRAINT enrollments_machine_id_fkey FOREIGN KEY (machine_id) REFERENCES public.subjects(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.enrollments
    ADD CONSTRAINT enrollments_node_id_fkey FOREIGN KEY (node_id) REFERENCES public.nodes(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.enrollments
    ADD CONSTRAINT enrollments_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.enrollments
    ADD CONSTRAINT enrollments_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.subjects(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.node_config_revisions
    ADD CONSTRAINT node_config_revisions_node_id_fkey FOREIGN KEY (node_id) REFERENCES public.nodes(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.node_events
    ADD CONSTRAINT node_events_node_id_fkey FOREIGN KEY (node_id) REFERENCES public.nodes(id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE ONLY public.node_grant_events
    ADD CONSTRAINT node_grant_events_node_grant_id_fkey FOREIGN KEY (node_grant_id) REFERENCES public.node_grants(id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE ONLY public.node_grant_events
    ADD CONSTRAINT node_grant_events_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.node_grant_slots
    ADD CONSTRAINT node_grant_slots_node_id_fkey FOREIGN KEY (node_id) REFERENCES public.nodes(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.node_grant_slots
    ADD CONSTRAINT node_grant_slots_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.node_grants
    ADD CONSTRAINT node_grants_node_id_fkey FOREIGN KEY (node_id) REFERENCES public.nodes(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.node_grants
    ADD CONSTRAINT node_grants_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.node_keys
    ADD CONSTRAINT node_keys_node_id_fkey FOREIGN KEY (node_id) REFERENCES public.nodes(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.node_presence
    ADD CONSTRAINT node_presence_node_id_fkey FOREIGN KEY (node_id) REFERENCES public.nodes(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.node_service_events
    ADD CONSTRAINT node_service_events_node_service_id_fkey FOREIGN KEY (node_service_id) REFERENCES public.node_services(id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE ONLY public.node_service_events
    ADD CONSTRAINT node_service_events_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.node_services
    ADD CONSTRAINT node_services_node_grants_fkey FOREIGN KEY (node_id, organization_id) REFERENCES public.node_grants(node_id, organization_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.nodes
    ADD CONSTRAINT nodes_case_runtime_id_fkey FOREIGN KEY (case_runtime_id) REFERENCES public.subjects(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.nodes
    ADD CONSTRAINT nodes_machine_id_fkey FOREIGN KEY (machine_id) REFERENCES public.subjects(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.nodes
    ADD CONSTRAINT nodes_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.subjects(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.org_egress_events
    ADD CONSTRAINT org_egress_events_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.org_egress
    ADD CONSTRAINT org_egress_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.org_egress
    ADD CONSTRAINT org_egress_selected_service_id_fkey FOREIGN KEY (selected_service_id) REFERENCES public.node_services(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.overlay_changes
    ADD CONSTRAINT overlay_changes_node_id_fkey FOREIGN KEY (node_id) REFERENCES public.nodes(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.overlay_prefixes
    ADD CONSTRAINT overlay_prefixes_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.overlay_render_marks
    ADD CONSTRAINT overlay_render_marks_node_id_fkey FOREIGN KEY (node_id) REFERENCES public.nodes(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.overlay_traffic_coverage
    ADD CONSTRAINT overlay_traffic_coverage_reporter_node_id_fkey FOREIGN KEY (reporter_node_id) REFERENCES public.nodes(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.overlay_traffic
    ADD CONSTRAINT overlay_traffic_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.overlay_traffic
    ADD CONSTRAINT overlay_traffic_peer_node_id_fkey FOREIGN KEY (peer_node_id) REFERENCES public.nodes(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.overlay_traffic
    ADD CONSTRAINT overlay_traffic_reporter_node_id_fkey FOREIGN KEY (reporter_node_id) REFERENCES public.nodes(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.reach_grant_events
    ADD CONSTRAINT reach_grant_events_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.reach_grant_events
    ADD CONSTRAINT reach_grant_events_reach_grant_id_fkey FOREIGN KEY (reach_grant_id) REFERENCES public.reach_grants(id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE ONLY public.reach_grants
    ADD CONSTRAINT reach_grants_grantee_node_grants_fkey FOREIGN KEY (grantee_node_id, organization_id) REFERENCES public.node_grants(node_id, organization_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.reach_grants
    ADD CONSTRAINT reach_grants_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.reach_grants
    ADD CONSTRAINT reach_grants_service_org_fkey FOREIGN KEY (service_id, organization_id) REFERENCES public.node_services(id, organization_id) ON DELETE CASCADE;

ALTER TABLE ONLY public.reach_refusal_mutes
    ADD CONSTRAINT reach_refusal_mutes_destination_node_id_fkey FOREIGN KEY (destination_node_id) REFERENCES public.nodes(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.reach_refusal_mutes
    ADD CONSTRAINT reach_refusal_mutes_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.reach_refusal_mutes
    ADD CONSTRAINT reach_refusal_mutes_source_node_id_fkey FOREIGN KEY (source_node_id) REFERENCES public.nodes(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.reach_refusal_mutes
    ADD CONSTRAINT reach_refusal_mutes_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.subjects(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.reach_refusals
    ADD CONSTRAINT reach_refusals_destination_node_id_fkey FOREIGN KEY (destination_node_id) REFERENCES public.nodes(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.reach_refusals
    ADD CONSTRAINT reach_refusals_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.networks(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.reach_refusals
    ADD CONSTRAINT reach_refusals_reporter_node_id_fkey FOREIGN KEY (reporter_node_id) REFERENCES public.nodes(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.reach_refusals
    ADD CONSTRAINT reach_refusals_source_node_id_fkey FOREIGN KEY (source_node_id) REFERENCES public.nodes(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.runtime_tokens
    ADD CONSTRAINT runtime_tokens_case_runtime_id_fkey FOREIGN KEY (case_runtime_id) REFERENCES public.subjects(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.runtime_tokens
    ADD CONSTRAINT runtime_tokens_enrollment_id_fkey FOREIGN KEY (enrollment_id) REFERENCES public.enrollments(id) ON DELETE SET NULL;

ALTER TABLE ONLY public.runtime_tokens
    ADD CONSTRAINT runtime_tokens_node_id_fkey FOREIGN KEY (node_id) REFERENCES public.nodes(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.world_revisions
    ADD CONSTRAINT world_revisions_node_id_fkey FOREIGN KEY (node_id) REFERENCES public.nodes(id) ON DELETE CASCADE;
