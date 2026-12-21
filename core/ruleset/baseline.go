package ruleset

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"sync"

	"github.com/sagernet/sing-box/common/srs"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/route/rule"
)

const (
	TagGeositeCN = "geosite-cn"
	TagGeoIPCN   = "geoip-cn"
	TagGeositeAI = "geosite-ai"
)

var builtinBaselines struct {
	once sync.Once
	data map[string][]byte
	err  error
}

func CompileSRS(plain option.PlainRuleSet) ([]byte, error) {
	if len(plain.Rules) == 0 {
		return nil, errors.New("rule-set must contain at least one rule")
	}
	var buf bytes.Buffer
	if err := srs.Write(&buf, plain, C.RuleSetVersionCurrent); err != nil {
		return nil, fmt.Errorf("encode binary srs: %w", err)
	}
	return buf.Bytes(), nil
}

func ValidateSRS(ctx context.Context, data []byte) error {
	if len(data) == 0 {
		return errors.New("srs payload is empty")
	}
	compat, err := srs.Read(bytes.NewReader(data), false)
	if err != nil {
		return fmt.Errorf("decode srs binary: %w", err)
	}
	plain, err := compat.Upgrade()
	if err != nil {
		return fmt.Errorf("upgrade srs rule-set: %w", err)
	}
	if len(plain.Rules) == 0 {
		return errors.New("srs rule-set contains no rules")
	}
	for i, hr := range plain.Rules {
		if _, parseErr := rule.NewHeadlessRule(ctx, hr); parseErr != nil {
			return fmt.Errorf("validate srs rule[%d]: %w", i, parseErr)
		}
	}
	return nil
}

func BuiltinBaseline(tag string) ([]byte, bool, error) {
	builtinBaselines.once.Do(initBuiltinBaselines)
	if builtinBaselines.err != nil {
		return nil, false, builtinBaselines.err
	}
	data, ok := builtinBaselines.data[tag]
	if !ok {
		return nil, false, nil
	}
	return bytes.Clone(data), true, nil
}

func initBuiltinBaselines() {
	defs := map[string]option.PlainRuleSet{
		TagGeositeCN: {
			Rules: []option.HeadlessRule{
				{
					Type: C.RuleTypeDefault,
					DefaultOptions: option.DefaultHeadlessRule{
						DomainSuffix: []string{
							"cn",
							"126.com",
							"163.com",
							"alicdn.com",
							"alipay.com",
							"aliyun.com",
							"aliyuncs.com",
							"baidu.com",
							"bdstatic.com",
							"bilibili.com",
							"bilivideo.com",
							"bytedance.com",
							"ctrip.com",
							"dingtalk.com",
							"douyin.com",
							"huawei.com",
							"jd.com",
							"meituan.com",
							"mi.com",
							"netease.com",
							"qq.com",
							"sina.com.cn",
							"sohu.com",
							"taobao.com",
							"tencent.com",
							"tmall.com",
							"weibo.com",
							"weixin.qq.com",
							"xiaomi.com",
							"zhihu.com",
						},
					},
				},
			},
		},
		TagGeoIPCN: {
			Rules: []option.HeadlessRule{
				{
					Type: C.RuleTypeDefault,
					DefaultOptions: option.DefaultHeadlessRule{
						IPCIDR: []string{
							"1.2.4.0/24",
							"36.96.0.0/11",
							"39.128.0.0/10",
							"42.80.0.0/12",
							"58.14.0.0/15",
							"59.32.0.0/11",
							"60.0.0.0/11",
							"61.128.0.0/10",
							"101.6.6.0/24",
							"110.16.0.0/12",
							"111.0.0.0/10",
							"112.0.0.0/10",
							"113.0.0.0/10",
							"114.64.0.0/10",
							"114.114.114.0/24",
							"115.0.0.0/10",
							"116.0.0.0/10",
							"117.0.0.0/10",
							"118.64.0.0/10",
							"119.0.0.0/10",
							"120.0.0.0/10",
							"121.0.0.0/10",
							"122.0.0.0/10",
							"123.0.0.0/10",
							"124.0.0.0/10",
							"125.0.0.0/10",
							"180.76.76.0/24",
							"182.0.0.0/10",
							"183.0.0.0/10",
							"218.0.0.0/10",
							"219.128.0.0/10",
							"220.160.0.0/11",
							"221.0.0.0/10",
							"222.0.0.0/10",
							"223.5.5.0/24",
							"223.6.6.0/24",
							"223.64.0.0/10",
						},
					},
				},
			},
		},
		TagGeositeAI: {
			Rules: []option.HeadlessRule{
				{
					Type: C.RuleTypeDefault,
					DefaultOptions: option.DefaultHeadlessRule{
						DomainSuffix: []string{
							"aistudio.google.com",
							"anthropic.com",
							"chatgpt.com",
							"claude.ai",
							"claude.com",
							"cohere.com",
							"copilot.github.com",
							"cursor.com",
							"cursor.sh",
							"deepmind.google",
							"gemini.google.com",
							"generativelanguage.googleapis.com",
							"githubcopilot.com",
							"grok.com",
							"huggingface.co",
							"mistral.ai",
							"oaistatic.com",
							"oaiusercontent.com",
							"openai.com",
							"perplexity.ai",
							"x.ai",
						},
					},
				},
			},
		},
	}

	compiled := make(map[string][]byte, len(defs))
	for tag, plain := range defs {
		raw, err := CompileSRS(plain)
		if err != nil {
			builtinBaselines.err = fmt.Errorf("compile builtin baseline %q: %w", tag, err)
			return
		}
		compiled[tag] = raw
	}
	builtinBaselines.data = compiled
}
