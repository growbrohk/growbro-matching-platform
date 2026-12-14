-- Close ticket sales 5 minutes after the purchased session starts.
-- Later sessions stay on sale. All-access (no time slot) uses session 1.
-- create_event_booking already calls this before inserting the order.

CREATE OR REPLACE FUNCTION public.validate_ticket_order_lines(
  p_event_id UUID,
  p_order_lines JSONB
)
RETURNS VOID
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_line JSONB;
  v_ticket_type_id UUID;
  v_valid_for_days TEXT;
  v_valid_for_slots TEXT[];
  v_slot_quotas JSONB;
  v_quota INTEGER;
  v_time_slot TEXT;
  v_qty INTEGER;
  v_sold BIGINT;
  v_pool_sold BIGINT;
  v_slot_quota INTEGER;
  v_pool_capacity INTEGER;
  v_slot_capacities JSONB;
  v_uses_pick_one BOOLEAN;
  v_has_pool BOOLEAN;
  v_lock_key TEXT;
  v_type_slot_key TEXT;
  v_agg_key TEXT;
  v_type_slot_qty JSONB := '{}'::jsonb;
  v_pool_slot_qty JSONB := '{}'::jsonb;
  v_agg_type_qty JSONB := '{}'::jsonb;
  v_req_qty INTEGER;
  v_event_start_at TIMESTAMPTZ;
  v_day_2_start_at TIMESTAMPTZ;
  v_day_3_start_at TIMESTAMPTZ;
  v_day_4_start_at TIMESTAMPTZ;
  v_day_5_start_at TIMESTAMPTZ;
  v_day_6_start_at TIMESTAMPTZ;
  v_day_7_start_at TIMESTAMPTZ;
  v_day_8_start_at TIMESTAMPTZ;
  v_day_9_start_at TIMESTAMPTZ;
  v_day_10_start_at TIMESTAMPTZ;
  v_slot_start TIMESTAMPTZ;
BEGIN
  SELECT
    e.slot_capacities,
    e.start_at,
    e.day_2_start_at,
    e.day_3_start_at,
    e.day_4_start_at,
    e.day_5_start_at,
    e.day_6_start_at,
    e.day_7_start_at,
    e.day_8_start_at,
    e.day_9_start_at,
    e.day_10_start_at
  INTO
    v_slot_capacities,
    v_event_start_at,
    v_day_2_start_at,
    v_day_3_start_at,
    v_day_4_start_at,
    v_day_5_start_at,
    v_day_6_start_at,
    v_day_7_start_at,
    v_day_8_start_at,
    v_day_9_start_at,
    v_day_10_start_at
  FROM events e
  WHERE e.id = p_event_id;

  FOR v_line IN SELECT * FROM jsonb_array_elements(p_order_lines)
  LOOP
    IF (v_line->>'ticket_type_id') IS NULL THEN
      RAISE EXCEPTION 'Order line must have ticket_type_id';
    END IF;

    v_ticket_type_id := (v_line->>'ticket_type_id')::UUID;
    v_qty := COALESCE((v_line->>'quantity')::INTEGER, 0);
    IF v_qty <= 0 THEN
      RAISE EXCEPTION 'Order line quantity must be positive';
    END IF;

    SELECT tt.valid_for_days, tt.valid_for_slots, tt.slot_quotas, tt.quota
    INTO v_valid_for_days, v_valid_for_slots, v_slot_quotas, v_quota
    FROM ticket_types tt
    WHERE tt.id = v_ticket_type_id
      AND tt.event_id = p_event_id
      AND tt.is_active = true;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Ticket type not found or inactive: %', v_ticket_type_id;
    END IF;

    v_uses_pick_one := ticket_type_uses_pick_one_slots(v_valid_for_days, v_valid_for_slots);
    v_time_slot := resolve_order_line_time_slot(v_line, p_event_id);

    v_slot_start := CASE
      WHEN v_time_slot IS NULL OR v_time_slot = 'day_1' THEN v_event_start_at
      WHEN v_time_slot = 'day_2' THEN v_day_2_start_at
      WHEN v_time_slot = 'day_3' THEN v_day_3_start_at
      WHEN v_time_slot = 'day_4' THEN v_day_4_start_at
      WHEN v_time_slot = 'day_5' THEN v_day_5_start_at
      WHEN v_time_slot = 'day_6' THEN v_day_6_start_at
      WHEN v_time_slot = 'day_7' THEN v_day_7_start_at
      WHEN v_time_slot = 'day_8' THEN v_day_8_start_at
      WHEN v_time_slot = 'day_9' THEN v_day_9_start_at
      WHEN v_time_slot = 'day_10' THEN v_day_10_start_at
      ELSE NULL
    END;

    IF v_slot_start IS NOT NULL AND now() > v_slot_start + interval '5 minutes' THEN
      RAISE EXCEPTION 'Ticket sales have closed for this ticket type';
    END IF;

    IF v_uses_pick_one AND v_time_slot IS NOT NULL THEN
      v_type_slot_key := v_ticket_type_id::text || ':' || v_time_slot;
      v_type_slot_qty := jsonb_set(
        v_type_slot_qty,
        ARRAY[v_type_slot_key],
        to_jsonb(COALESCE((v_type_slot_qty->>v_type_slot_key)::integer, 0) + v_qty)
      );
      v_pool_slot_qty := jsonb_set(
        v_pool_slot_qty,
        ARRAY[v_time_slot],
        to_jsonb(COALESCE((v_pool_slot_qty->>v_time_slot)::integer, 0) + v_qty)
      );
    ELSE
      v_agg_key := v_ticket_type_id::text;
      v_agg_type_qty := jsonb_set(
        v_agg_type_qty,
        ARRAY[v_agg_key],
        to_jsonb(COALESCE((v_agg_type_qty->>v_agg_key)::integer, 0) + v_qty)
      );
    END IF;
  END LOOP;

  FOR v_lock_key IN
    SELECT lock_key FROM (
      SELECT DISTINCT 'event_slot:' || p_event_id::text || ':' || key AS lock_key, 1 AS ord, key AS sort_k
      FROM jsonb_object_keys(v_pool_slot_qty) AS key
      UNION ALL
      SELECT DISTINCT 'ticket_slot:' || split_part(key, ':', 1) || ':' || split_part(key, ':', 2), 2, key
      FROM jsonb_object_keys(v_type_slot_qty) AS key
      UNION ALL
      SELECT DISTINCT 'ticket_agg:' || key, 3, key
      FROM jsonb_object_keys(v_agg_type_qty) AS key
    ) locks
    ORDER BY ord, sort_k
  LOOP
    PERFORM pg_advisory_xact_lock(hashtext(v_lock_key));
  END LOOP;

  FOR v_type_slot_key, v_req_qty IN
    SELECT key, value::integer FROM jsonb_each_text(v_type_slot_qty)
  LOOP
    v_ticket_type_id := split_part(v_type_slot_key, ':', 1)::UUID;
    v_time_slot := split_part(v_type_slot_key, ':', 2);

    SELECT tt.valid_for_days, tt.slot_quotas, tt.quota
    INTO v_valid_for_days, v_slot_quotas, v_quota
    FROM ticket_types tt
    WHERE tt.id = v_ticket_type_id;

    IF v_slot_quotas IS NOT NULL AND (v_slot_quotas ? v_time_slot) THEN
      v_slot_quota := (v_slot_quotas->>v_time_slot)::INTEGER;
    ELSIF public.is_single_time_slot(v_valid_for_days) AND v_valid_for_days = v_time_slot THEN
      v_slot_quota := v_quota;
    ELSE
      v_slot_quota := NULL;
    END IF;

    IF v_slot_quota IS NULL OR v_slot_quota < 1 THEN
      RAISE EXCEPTION 'No inventory configured for time slot %', v_time_slot;
    END IF;

    v_sold := count_paid_tickets_for_inventory(v_ticket_type_id, v_time_slot);
    IF v_sold + v_req_qty > v_slot_quota THEN
      RAISE EXCEPTION 'Insufficient tickets remaining for the selected time slot';
    END IF;
  END LOOP;

  FOR v_time_slot, v_req_qty IN
    SELECT key, value::integer FROM jsonb_each_text(v_pool_slot_qty)
  LOOP
    v_has_pool := v_slot_capacities IS NOT NULL
      AND v_slot_capacities != '{}'::jsonb
      AND (v_slot_capacities ? v_time_slot);

    IF v_has_pool THEN
      v_pool_capacity := (v_slot_capacities->>v_time_slot)::INTEGER;
      IF v_pool_capacity IS NULL OR v_pool_capacity < 1 THEN
        RAISE EXCEPTION 'No venue capacity configured for time slot %', v_time_slot;
      END IF;
      v_pool_sold := count_paid_tickets_for_event_slot(p_event_id, v_time_slot);
      IF v_pool_sold + v_req_qty > v_pool_capacity THEN
        RAISE EXCEPTION 'Insufficient venue capacity for the selected time slot';
      END IF;
    END IF;
  END LOOP;

  FOR v_agg_key, v_req_qty IN
    SELECT key, value::integer FROM jsonb_each_text(v_agg_type_qty)
  LOOP
    v_ticket_type_id := v_agg_key::UUID;
    SELECT tt.quota INTO v_quota FROM ticket_types tt WHERE tt.id = v_ticket_type_id;
    v_sold := count_paid_tickets_for_inventory(v_ticket_type_id, NULL);
    IF v_sold + v_req_qty > v_quota THEN
      RAISE EXCEPTION 'Insufficient tickets remaining';
    END IF;
  END LOOP;
END;
$$;
