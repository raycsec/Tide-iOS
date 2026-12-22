import Foundation
func tr(_ key:String)->String {
    Bundle.main.localizedString(forKey:key,value:key,table:nil)
}
func fmt(_ key:String,_ args:CVarArg...)->String {
    String(format:tr(key),locale:Locale.current,arguments:args)
}

enum MediaText {
    static func photos(_ n:Int)->String { n==1 ? tr("1 张图片"):fmt("%ld 张图片",n) }
    static func live(_ n:Int)->String { n==1 ? tr("1 张实况"):fmt("%ld 张实况",n) }
    static func videos(_ n:Int)->String { n==1 ? tr("1 段视频"):fmt("%ld 段视频",n) }
    static func repeats(_ n:Int)->String { n==1 ? tr("合并重复 1 项"):fmt("合并重复 %ld 项",n) }
    static func summary(photos:Int,live:Int,videos:Int,text:Bool=false)->String {
        var parts=[String]()
        if photos>0 {parts.append(Self.photos(photos))}
        if live>0 {parts.append(Self.live(live))}
        if videos>0 {parts.append(videos==1 ? tr("视频"):Self.videos(videos))}
        if text {parts.append(tr("文案"))}
        return parts.joined(separator:" · ")
    }
}
