package helper

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"

	"github.com/QuantumNous/new-api/relaykit/dto"
	"github.com/QuantumNous/new-api/relaykit/types"
	"github.com/tidwall/gjson"
)

// ValidateOpenAIResponsesGuard rejects Responses requests carrying structural
// errors known to fail upstream validation, returning 403 so clients display
// actionable upgrade/new-thread guidance instead of silently retrying.
func ValidateOpenAIResponsesGuard(model string, input json.RawMessage, reasoning *dto.Reasoning) *types.NewAPIError {
	if apiErr := ValidateOpenAIResponsesInputGuard(model, input); apiErr != nil {
		return apiErr
	}
	if matched, suffixNone := isAstraNoNoneReasoningModel(model); matched {
		if suffixNone {
			return newUnsupportedNoneReasoningError("model")
		}
		if reasoning != nil && strings.EqualFold(strings.TrimSpace(reasoning.Effort), "none") {
			return newUnsupportedNoneReasoningError("reasoning.effort")
		}
	}
	return nil
}

// ValidateOpenAIResponsesInputGuard checks that OpenAI native Responses models
// do not receive non-empty content arrays inside replayed reasoning items.
func ValidateOpenAIResponsesInputGuard(model string, input json.RawMessage) *types.NewAPIError {
	if !isOpenAIOpaqueReasoningModel(model) {
		return nil
	}
	trimmed := bytes.TrimSpace(input)
	if len(trimmed) == 0 || trimmed[0] != '[' {
		return nil
	}
	parsed := gjson.ParseBytes(trimmed)
	if !parsed.IsArray() {
		return nil
	}
	for idx, item := range parsed.Array() {
		if !item.IsObject() || item.Get("type").String() != "reasoning" {
			continue
		}
		content := item.Get("content")
		if content.IsArray() && len(content.Array()) > 0 {
			return newIncompatibleResponsesReasoningContentError(idx)
		}
	}
	return nil
}

// ValidateOpenAIChatGuard rejects Chat Completions requests carrying reasoning
// settings unsupported by the requested model.
func ValidateOpenAIChatGuard(req *dto.GeneralOpenAIRequest) *types.NewAPIError {
	if req == nil {
		return nil
	}
	matched, suffixNone := isAstraNoNoneReasoningModel(req.Model)
	if !matched {
		return nil
	}
	if strings.EqualFold(strings.TrimSpace(req.ReasoningEffort), "none") {
		return newUnsupportedNoneReasoningError("reasoning_effort")
	}
	if len(req.Reasoning) > 0 && strings.EqualFold(strings.TrimSpace(gjson.GetBytes(req.Reasoning, "effort").String()), "none") {
		return newUnsupportedNoneReasoningError("reasoning.effort")
	}
	if suffixNone {
		return newUnsupportedNoneReasoningError("model")
	}
	return nil
}

func normalizeGuardBaseModel(model string) string {
	m := strings.ToLower(strings.TrimSpace(model))
	if idx := strings.LastIndexByte(m, '/'); idx >= 0 {
		m = m[idx+1:]
	}
	return m
}

func isOpenAIOpaqueReasoningModel(model string) bool {
	m := normalizeGuardBaseModel(model)
	if m == "" || strings.HasPrefix(m, "gpt-oss") {
		return false
	}
	if strings.HasPrefix(m, "gpt-") || strings.HasPrefix(m, "chatgpt-") || strings.HasPrefix(m, "codex-") {
		return true
	}
	if m == "o1" || strings.HasPrefix(m, "o1-") ||
		m == "o3" || strings.HasPrefix(m, "o3-") ||
		m == "o4" || strings.HasPrefix(m, "o4-") {
		return true
	}
	return false
}

func isAstraNoNoneReasoningModel(model string) (matched bool, suffixNone bool) {
	m := normalizeGuardBaseModel(model)
	if m == "gpt-6.3-astra" {
		return true, false
	}
	if m == "gpt-6.3-astra-none" {
		return true, true
	}
	if strings.HasPrefix(m, "gpt-6.3-astra-") {
		return true, false
	}
	return false, false
}

func newIncompatibleResponsesReasoningContentError(idx int) *types.NewAPIError {
	param := fmt.Sprintf("input[%d].content", idx)
	return types.WithOpenAIError(types.OpenAIError{
		Message: fmt.Sprintf("Invalid '%s': 当前会话包含不兼容的历史推理内容（OpenAI Responses 接口要求 reasoning 项的 content 数组为空）。请新建会话（New Thread），并将 Codex 客户端升级至 v0.177.4 或更高正式版。", param),
		Type:    "invalid_request_error",
		Param:   param,
		Code:    "invalid_request_error",
	}, http.StatusForbidden, types.ErrOptionWithSkipRetry())
}

func newUnsupportedNoneReasoningError(param string) *types.NewAPIError {
	return types.WithOpenAIError(types.OpenAIError{
		Message: "Unsupported value: 模型 gpt-6.3-astra 不支持思考强度 'none'（支持 low / medium / high / xhigh / max），请调整思考强度配置或将客户端升级至 v0.177.4+ 并新建会话。",
		Type:    "invalid_request_error",
		Param:   param,
		Code:    "unsupported_value",
	}, http.StatusForbidden, types.ErrOptionWithSkipRetry())
}
