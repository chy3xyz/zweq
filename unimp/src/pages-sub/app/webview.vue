<script setup lang="ts">
import { ref } from 'vue'
import { onLoad } from '@dcloudio/uni-app'
import { getAppWebview } from '@/api/app-webview'

definePage({
  style: {
    navigationStyle: 'custom',
    navigationBarTitleText: '应用',
  },
})

const url = ref('')
const title = ref('应用')
const errorText = ref('')

function safeDecode(s: string | undefined): string {
  if (!s)
    return ''
  try {
    return decodeURIComponent(s)
  }
  catch {
    return s
  }
}

onLoad((options) => {
  const q = options as Record<string, string> | undefined
  if (q?.title)
    title.value = safeDecode(q.title)
  const directUrl = safeDecode(q?.url)
  if (directUrl) {
    url.value = directUrl
    return
  }
  const slug = q?.slug
  if (!slug) {
    errorText.value = '缺少 slug 或 url 参数'
    return
  }
  const module = q?.module
  getAppWebview(slug, module).then((res) => {
    url.value = res.url
    if (res.title)
      title.value = res.title
  }).catch((err: unknown) => {
    const message = err && typeof err === 'object' && 'message' in err ? String((err as { message?: unknown }).message) : ''
    errorText.value = message || '加载失败'
  })
})
</script>

<template>
  <web-view v-if="url" :src="url" :title="title" />
  <view v-else class="state">
    <text class="state-text">{{ errorText || '加载中…' }}</text>
  </view>
</template>

<style scoped>
.state {
  min-height: 100vh;
  display: flex;
  align-items: center;
  justify-content: center;
  padding: 40rpx;
}
.state-text {
  font-size: 14px;
  color: #94a3b8;
}
</style>
