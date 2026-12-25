#+test
package tests

import "core:encoding/json"
import "core:log"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"

import "src:common"
import "src:server"

@(private = "file")
cancellation_test_mutex: sync.Mutex

@(private = "file")
Cancel_Capture :: struct {
	buf: strings.Builder,
}

@(private = "file")
cancel_capture_write :: proc(handle: rawptr, data: []byte) -> (int, int) {
	cap := cast(^Cancel_Capture)handle
	strings.write_bytes(&cap.buf, data)
	return len(data), 0
}

@(private = "file")
parse_framed_json_messages :: proc(raw: string, allocator := context.temp_allocator) -> [dynamic]json.Value {
	msgs := make([dynamic]json.Value, allocator)
	rest := raw
	for len(rest) > 0 {
		header_end := strings.index(rest, "\r\n\r\n")
		if header_end == -1 {
			break
		}
		header := rest[:header_end]
		cl_idx := strings.index(header, "Content-Length:")
		if cl_idx == -1 {
			break
		}
		cl_str := strings.trim_space(header[cl_idx + len("Content-Length:"):])
		content_len, ok := strconv.parse_int(cl_str)
		if !ok {
			break
		}
		body_start := header_end + 4
		body_end := body_start + content_len
		if body_end > len(rest) {
			break
		}
		body := rest[body_start:body_end]
		val, err := json.parse_string(body, allocator = allocator, parse_integers = true)
		if err == .None {
			append(&msgs, val)
		}
		rest = rest[body_end:]
	}
	return msgs
}

@(private = "file")
parse_req_json :: proc(t: ^testing.T, s: string) -> (json.Value, server.RequestId) {
	val, err := json.parse_string(s, allocator = context.allocator, parse_integers = true)
	testing.expect_value(t, err, json.Error.None)
	root := val.(json.Object)
	id: server.RequestId = nil
	if id_val, ok := root["id"]; ok {
		#partial switch v in id_val {
		case json.Integer:
			id = i64(v)
		case json.String:
			id = v
		}
	}
	return val, id
}

@(private = "file")
find_response_error_code :: proc(msgs: []json.Value, want_id: server.RequestId) -> (code: i64, message: string, found: bool) {
	for m in msgs {
		obj, is_obj := m.(json.Object)
		if !is_obj {
			continue
		}
		id_val, has_id := obj["id"]
		if !has_id {
			continue
		}
		matched := false
		switch wid in want_id {
		case i64:
			if iv, ok := id_val.(json.Integer); ok && i64(iv) == wid {
				matched = true
			}
		case string:
			if sv, ok := id_val.(json.String); ok && sv == wid {
				matched = true
			}
		}
		if !matched {
			continue
		}
		err_obj, has_err := obj["error"].(json.Object)
		if !has_err {
			return 0, "", false
		}
		c, _ := err_obj["code"].(json.Integer)
		msg, _ := err_obj["message"].(json.String)
		return i64(c), msg, true
	}
	return 0, "", false
}

@(test)
cancel_queued_requests_int_and_string_ids :: proc(t: ^testing.T) {
	sync.mutex_guard(&cancellation_test_mutex)
	orig_running := common.config.running
	common.config.running = false
	defer {
		common.config.running = orig_running
		delete(server.requests)
		server.requests = nil
		delete(server.deletings)
		server.deletings = nil
	}

	server.requests = make([dynamic]server.Request, context.allocator)
	server.deletings = make([dynamic]server.Request, context.allocator)

	cap := Cancel_Capture {
		buf = strings.builder_make(context.allocator),
	}
	defer strings.builder_destroy(&cap.buf)
	writer := server.make_writer(cancel_capture_write, &cap)

	config := common.Config{}

	v1, id1 := parse_req_json(t, `{"jsonrpc":"2.0","id":10,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///a.odin"},"position":{"line":0,"character":0}}}`)
	v2, id2 := parse_req_json(t, `{"jsonrpc":"2.0","id":"req-20","method":"textDocument/foldingRange","params":{"textDocument":{"uri":"file:///b.odin"}}}`)
	append(&server.requests, server.Request{id = id1, value = v1, sequence = 1})
	append(&server.requests, server.Request{id = id2, value = v2, sequence = 2})

	c1, err1 := json.parse_string(`{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":10}}`, allocator = context.allocator, parse_integers = true)
	testing.expect_value(t, err1, json.Error.None)
	defer json.destroy_value(c1)

	c2, err2 := json.parse_string(`{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":"req-20"}}`, allocator = context.allocator, parse_integers = true)
	testing.expect_value(t, err2, json.Error.None)
	defer json.destroy_value(c2)

	cid1, ok1 := server.parse_cancel_request_id(c1.(json.Object))
	cid2, ok2 := server.parse_cancel_request_id(c2.(json.Object))
	testing.expect(t, ok1)
	testing.expect(t, ok2)

	sync.mutex_lock(&server.requests_mutex)
	server.cancel_request_by_id_locked(cid1)
	server.cancel_request_by_id_locked(cid2)
	sync.mutex_unlock(&server.requests_mutex)

	orig_logger := context.logger
	context.logger = log.nil_logger()
	server.consume_requests(&config, &writer)
	context.logger = orig_logger

	testing.expect_value(t, len(server.requests), 0)
	testing.expect_value(t, len(server.deletings), 0)

	msgs := parse_framed_json_messages(strings.to_string(cap.buf), context.temp_allocator)
	testing.expect_value(t, len(msgs), 2)

	code1, msg1, found1 := find_response_error_code(msgs[:], i64(10))
	testing.expect(t, found1)
	testing.expect_value(t, code1, i64(common.Error.RequestCancelled))
	testing.expect_value(t, msg1, "Request cancelled")

	code2, msg2, found2 := find_response_error_code(msgs[:], "req-20")
	testing.expect(t, found2)
	testing.expect_value(t, code2, i64(common.Error.RequestCancelled))
	testing.expect_value(t, msg2, "Request cancelled")
}

@(test)
cancel_active_request_sets_flag :: proc(t: ^testing.T) {
	sync.mutex_guard(&cancellation_test_mutex)
	defer {
		sync.mutex_lock(&server.requests_mutex)
		server.active_request_has_id = false
		server.active_request_id = nil
		server.active_request_cancelled = false
		for d in server.deletings {
			if s, ok := d.id.(string); ok {
				delete(s)
			}
		}
		delete(server.deletings)
		server.deletings = nil
		sync.mutex_unlock(&server.requests_mutex)
	}

	server.deletings = make([dynamic]server.Request, context.allocator)

	// Integer active ID
	sync.mutex_lock(&server.requests_mutex)
	server.active_request_has_id = true
	server.active_request_id = i64(42)
	server.active_request_cancelled = false

	hit_miss := server.cancel_request_by_id_locked(i64(99))
	testing.expect(t, !hit_miss)
	testing.expect(t, !server.request_is_cancelled())

	hit_int := server.cancel_request_by_id_locked(i64(42))
	sync.mutex_unlock(&server.requests_mutex)
	testing.expect(t, hit_int)
	testing.expect(t, server.request_is_cancelled())

	// String active ID
	sync.mutex_lock(&server.requests_mutex)
	server.active_request_has_id = true
	server.active_request_id = "active-str"
	server.active_request_cancelled = false

	hit_str := server.cancel_request_by_id_locked(strings.clone("active-str"))
	sync.mutex_unlock(&server.requests_mutex)
	testing.expect(t, hit_str)
	testing.expect(t, server.request_is_cancelled())
}

@(test)
queue_superseding_cancels_stale_requests :: proc(t: ^testing.T) {
	sync.mutex_guard(&cancellation_test_mutex)
	orig_running := common.config.running
	common.config.running = false
	defer {
		common.config.running = orig_running
		delete(server.requests)
		server.requests = nil
		delete(server.deletings)
		server.deletings = nil
	}

	server.requests = make([dynamic]server.Request, context.allocator)
	server.deletings = make([dynamic]server.Request, context.allocator)

	cap := Cancel_Capture {
		buf = strings.builder_make(context.allocator),
	}
	defer strings.builder_destroy(&cap.buf)
	writer := server.make_writer(cancel_capture_write, &cap)

	config := common.Config{}

	v_inlay_old, id_inlay_old := parse_req_json(t, `{"jsonrpc":"2.0","id":1,"method":"textDocument/inlayHint","params":{"textDocument":{"uri":"file:///dup.odin"},"range":{"start":{"line":0,"character":0},"end":{"line":1,"character":0}}}}`)
	v_inlay_new, id_inlay_new := parse_req_json(t, `{"jsonrpc":"2.0","id":2,"method":"textDocument/inlayHint","params":{"textDocument":{"uri":"file:///dup.odin"},"range":{"start":{"line":0,"character":0},"end":{"line":1,"character":0}}}}`)
	v_comp_old, id_comp_old := parse_req_json(t, `{"jsonrpc":"2.0","id":3,"method":"textDocument/completion","params":{"textDocument":{"uri":"file:///chg.odin"},"position":{"line":0,"character":0}}}`)
	v_chg_comp, id_chg_comp := parse_req_json(t, `{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///chg.odin","version":2},"contentChanges":[]}}`)
	v_sem_old, id_sem_old := parse_req_json(t, `{"jsonrpc":"2.0","id":4,"method":"textDocument/semanticTokens/full","params":{"textDocument":{"uri":"file:///sem.odin"}}}`)
	v_chg_sem, id_chg_sem := parse_req_json(t, `{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///sem.odin","version":2},"contentChanges":[]}}`)

	// Non-cancelled requests are not destroyed by cancel(), so clean them up here.
	defer json.destroy_value(v_inlay_new)
	defer json.destroy_value(v_chg_comp)
	defer json.destroy_value(v_chg_sem)

	append(&server.requests, server.Request{id = id_inlay_old, value = v_inlay_old, sequence = 1})
	append(&server.requests, server.Request{id = id_inlay_new, value = v_inlay_new, sequence = 2})
	append(&server.requests, server.Request{id = id_comp_old, value = v_comp_old, sequence = 3})
	append(&server.requests, server.Request{id = id_chg_comp, value = v_chg_comp, sequence = 4})
	append(&server.requests, server.Request{id = id_sem_old, value = v_sem_old, sequence = 5})
	append(&server.requests, server.Request{id = id_chg_sem, value = v_chg_sem, sequence = 6})

	testing.expect(t, server.request_is_superseded(server.requests[:], 0))
	testing.expect(t, !server.request_is_superseded(server.requests[:], 1))
	testing.expect(t, server.request_is_superseded(server.requests[:], 2))
	testing.expect(t, server.request_is_superseded(server.requests[:], 4))

	orig_logger := context.logger
	context.logger = log.nil_logger()
	server.consume_requests(&config, &writer)
	context.logger = orig_logger

	testing.expect_value(t, len(server.requests), 0)

	msgs := parse_framed_json_messages(strings.to_string(cap.buf), context.temp_allocator)

	c1, _, f1 := find_response_error_code(msgs[:], i64(1))
	testing.expect(t, f1)
	testing.expect_value(t, c1, i64(common.Error.RequestCancelled))

	// Latest inlayHint ran (fails with InternalError since doc isn't open), not RequestCancelled.
	c2, _, f2 := find_response_error_code(msgs[:], i64(2))
	testing.expect(t, f2)
	testing.expect_value(t, c2, i64(common.Error.InternalError))

	c3, _, f3 := find_response_error_code(msgs[:], i64(3))
	testing.expect(t, f3)
	testing.expect_value(t, c3, i64(common.Error.RequestCancelled))

	c4, _, f4 := find_response_error_code(msgs[:], i64(4))
	testing.expect(t, f4)
	testing.expect_value(t, c4, i64(common.Error.RequestCancelled))
}

@(test)
marshal_selection_range_and_folding_range :: proc(t: ^testing.T) {
	// SelectionRange with parent == nil
	sr_leaf := server.SelectionRange {
		range  = {start = {line = 1, character = 2}, end = {line = 1, character = 5}},
		parent = nil,
	}
	leaf_bytes, leaf_err := server.marshal(sr_leaf, {}, context.allocator)
	testing.expect_value(t, leaf_err, nil)
	defer delete(leaf_bytes)

	leaf_val, leaf_parse_err := json.parse_string(string(leaf_bytes), allocator = context.allocator, parse_integers = true)
	testing.expect_value(t, leaf_parse_err, json.Error.None)
	defer json.destroy_value(leaf_val)
	leaf_obj := leaf_val.(json.Object)
	testing.expect(t, "range" in leaf_obj)
	testing.expect(t, "parent" not_in leaf_obj)

	// Nested SelectionRange with parent != nil
	sr_child := server.SelectionRange {
		range  = {start = {line = 1, character = 3}, end = {line = 1, character = 4}},
		parent = &sr_leaf,
	}
	child_bytes, child_err := server.marshal(sr_child, {}, context.allocator)
	testing.expect_value(t, child_err, nil)
	defer delete(child_bytes)

	child_val, child_parse_err := json.parse_string(string(child_bytes), allocator = context.allocator, parse_integers = true)
	testing.expect_value(t, child_parse_err, json.Error.None)
	defer json.destroy_value(child_val)
	child_obj := child_val.(json.Object)
	parent_obj, has_parent := child_obj["parent"].(json.Object)
	testing.expect(t, has_parent)
	testing.expect(t, "range" in parent_obj)
	testing.expect(t, "parent" not_in parent_obj)

	// FoldingRange with nil Maybe fields
	fr_min := server.FoldingRange {
		startLine = 3,
		endLine   = 10,
	}
	fr_min_bytes, fr_min_err := server.marshal(fr_min, {}, context.allocator)
	testing.expect_value(t, fr_min_err, nil)
	defer delete(fr_min_bytes)

	fr_min_val, fr_min_parse_err := json.parse_string(string(fr_min_bytes), allocator = context.allocator, parse_integers = true)
	testing.expect_value(t, fr_min_parse_err, json.Error.None)
	defer json.destroy_value(fr_min_val)
	fr_min_obj := fr_min_val.(json.Object)
	testing.expect_value(t, fr_min_obj["startLine"].(json.Integer), i64(3))
	testing.expect_value(t, fr_min_obj["endLine"].(json.Integer), i64(10))
	testing.expect(t, "startCharacter" not_in fr_min_obj)
	testing.expect(t, "endCharacter" not_in fr_min_obj)
	testing.expect(t, "kind" not_in fr_min_obj)

	// FoldingRange with non-nil Maybe fields
	fr_full := server.FoldingRange {
		startLine      = 0,
		startCharacter = 2,
		endLine        = 5,
		endCharacter   = 8,
		kind           = "imports",
	}
	fr_full_bytes, fr_full_err := server.marshal(fr_full, {}, context.allocator)
	testing.expect_value(t, fr_full_err, nil)
	defer delete(fr_full_bytes)

	fr_full_val, fr_full_parse_err := json.parse_string(string(fr_full_bytes), allocator = context.allocator, parse_integers = true)
	testing.expect_value(t, fr_full_parse_err, json.Error.None)
	defer json.destroy_value(fr_full_val)
	fr_full_obj := fr_full_val.(json.Object)
	testing.expect_value(t, fr_full_obj["startCharacter"].(json.Integer), i64(2))
	testing.expect_value(t, fr_full_obj["endCharacter"].(json.Integer), i64(8))
	testing.expect_value(t, fr_full_obj["kind"].(json.String), "imports")
}

@(test)
unmarshal_call_hierarchy_and_selection_params :: proc(t: ^testing.T) {
	raw := `{"item":{"name":"foo","kind":12,"detail":"proc()","uri":"file:///a.odin","range":{"start":{"line":1,"character":0},"end":{"line":4,"character":1}},"selectionRange":{"start":{"line":1,"character":0},"end":{"line":1,"character":3}}}}`
	val, parse_err := json.parse_string(raw, allocator = context.allocator, parse_integers = true)
	testing.expect_value(t, parse_err, json.Error.None)
	defer json.destroy_value(val)

	params: server.CallHierarchyIncomingCallsParams
	uerr := server.unmarshal(val, params, context.temp_allocator)
	testing.expect_value(t, uerr, nil)
	testing.expect_value(t, params.item.name, "foo")
	testing.expect_value(t, params.item.kind, server.SymbolKind.Function)
	detail, has_detail := params.item.detail.?
	testing.expect(t, has_detail)
	testing.expect_value(t, detail, "proc()")
	testing.expect_value(t, params.item.uri, "file:///a.odin")
	testing.expect_value(t, params.item.range.end.line, 4)
	testing.expect_value(t, params.item.selectionRange.end.character, 3)

	raw_null_detail := `{"item":{"name":"bar","kind":12,"detail":null,"uri":"file:///b.odin","range":{"start":{"line":0,"character":0},"end":{"line":2,"character":1}},"selectionRange":{"start":{"line":0,"character":0},"end":{"line":0,"character":3}}}}`
	val2, parse_err2 := json.parse_string(raw_null_detail, allocator = context.allocator, parse_integers = true)
	testing.expect_value(t, parse_err2, json.Error.None)
	defer json.destroy_value(val2)

	out_params: server.CallHierarchyOutgoingCallsParams
	uerr2 := server.unmarshal(val2, out_params, context.temp_allocator)
	testing.expect_value(t, uerr2, nil)
	testing.expect_value(t, out_params.item.name, "bar")
	testing.expect_value(t, out_params.item.kind, server.SymbolKind.Function)
	testing.expect(t, out_params.item.detail == nil)

	raw_sel := `{"textDocument":{"uri":"file:///a.odin"},"positions":[{"line":2,"character":4},{"line":5,"character":1}]}`
	val3, parse_err3 := json.parse_string(raw_sel, allocator = context.allocator, parse_integers = true)
	testing.expect_value(t, parse_err3, json.Error.None)
	defer json.destroy_value(val3)

	sel_params: server.SelectionRangeParams
	uerr3 := server.unmarshal(val3, sel_params, context.temp_allocator)
	testing.expect_value(t, uerr3, nil)
	testing.expect_value(t, sel_params.textDocument.uri, "file:///a.odin")
	testing.expect_value(t, len(sel_params.positions), 2)
	testing.expect_value(t, sel_params.positions[0].line, 2)
	testing.expect_value(t, sel_params.positions[1].character, 1)

	raw_fold := `{"textDocument":{"uri":"file:///fold.odin"}}`
	val4, parse_err4 := json.parse_string(raw_fold, allocator = context.allocator, parse_integers = true)
	testing.expect_value(t, parse_err4, json.Error.None)
	defer json.destroy_value(val4)

	fold_params: server.FoldingRangeParams
	uerr4 := server.unmarshal(val4, fold_params, context.temp_allocator)
	testing.expect_value(t, uerr4, nil)
	testing.expect_value(t, fold_params.textDocument.uri, "file:///fold.odin")
}
