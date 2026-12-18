<script setup lang="ts">
import { ref } from 'vue'
import { onShow } from '@dcloudio/uni-app'
import type { IAppWebview } from '@/api/app-webview'
import { listAppWebviews } from '@/api/app-webview'

definePage({
  style: {
    navigationStyle: 'custom',
    navigationBarTitleText: '我的应用',
  },
})

const apps = ref<IAppWebview[]>([])
const loading = ref(false)
const loaded = ref(false)

function load() {
  loading.value = true
  listAppWebviews().then((res) => {
    apps.value = res.items ?? []
  }).catch(() => {
    apps.value = []
  }).finally(() => {
    loading.value = false
    loaded.value = true
  })
}

function openApp(app: IAppWebview) {
  const title = encodeURIComponent(app.title || app.name)
  const mod = app.module ? `&module=${encodeURIComponent(app.module)}` : ''
  uni.navigateTo({ url: `/pages-sub/app/webview?slug=${encodeURIComponent(app.slug)}&title=${title}${mod}` })
}

onShow(load)
</script>

<template>
  <view class="page">
    <fg-navbar title="我的应用" />
    <view v-if="loaded && apps.length === 0" class="empty">
      <text class="empty-text">暂无可用的应用</text>
    </view>
    <view class="app-list">
      <view v-for="app in apps" :key="[app.slug, app.module || ''].join(':')" class="app-item" @click="openApp(app)">
        <text class="app-name">{{ app.title || app.name }}</text>
        <text class="app-arrow">›</text>
      </view>
    </view>
  </view>
</template>

<style scoped>
.page {
  min-height: 100vh;
  background: #f8f8f8;
}
.app-list {
  padding: 24rpx;
  display: flex;
  flex-direction: column;
  gap: 16rpx;
}
.app-item {
  display: flex;
  align-items: center;
  justify-content: space-between;
  padding: 32rpx;
  background: #ffffff;
  border-radius: 16rpx;
}
.app-name {
  font-size: 15px;
  color: #1e293b;
}
.app-arrow {
  font-size: 18px;
  color: #94a3b8;
}
.empty {
  padding: 80rpx;
  display: flex;
  align-items: center;
  justify-content: center;
}
.empty-text {
  font-size: 13px;
  color: #94a3b8;
}
</style>
