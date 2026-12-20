import Foundation
func tr(_ key:String)->String {
    Bundle.main.localizedString(forKey:key,value:key,table:nil)
}
func fmt(_ key:String,_ args:CVarArg...)->String {
    String(format:tr(key),locale:Locale.current,arguments:args)
}
