import XCTest
@testable import IdeaLightRunCore

final class WorkspaceParserTests: XCTestCase {
    func testWorkspaceOnlyParsesRunManagerComponent() throws {
        // workspace.xml 里包含 PropertiesComponent / UsageView 等无关组件，
        // 以及 default="true" 模板，都不应出现在结果中。
        let file = Fixtures.url("MavenSingleProject").appendingPathComponent(".idea/workspace.xml")
        let configs = try WorkspaceRunConfigurationParser.parse(fileURL: file)

        XCTAssertEqual(configs.count, 1)
        let tool = try XCTUnwrap(configs.first)
        XCTAssertEqual(tool.name, "ToolApplication")
        XCTAssertEqual(tool.type, .application)
        XCTAssertEqual(tool.mainClass, "com.example.tool.ToolApplication")
        XCTAssertEqual(tool.moduleName, "idealightrun-demo")
        XCTAssertEqual(tool.source.kind, .workspaceXML)
    }

    func testWorkspaceParsesMavenAlwaysUpdateSnapshots() throws {
        let fm = FileManager.default
        let file = fm.temporaryDirectory
            .appendingPathComponent("lr-workspace-\(UUID().uuidString).xml")
        addTeardownBlock { try? fm.removeItem(at: file) }
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <project version="4">
          <component name="MavenImportPreferences">
            <option name="generalSettings">
              <MavenGeneralSettings>
                <option name="alwaysUpdateSnapshots" value="true" />
                <option name="mavenHomeTypeForPersistence" value="CUSTOM" />
              </MavenGeneralSettings>
            </option>
            <option name="explicitlyDisabledProfiles" value="prod" />
          </component>
          <component name="RunManager">
            <configuration name="ToolApplication" type="Application" factoryName="Application">
              <option name="MAIN_CLASS_NAME" value="com.example.tool.ToolApplication" />
              <module name="idealightrun-demo" />
            </configuration>
          </component>
        </project>
        """.write(to: file, atomically: true, encoding: .utf8)

        let outcome = try WorkspaceRunConfigurationParser.parseOutcome(fileURL: file)
        XCTAssertTrue(outcome.mavenSettings.alwaysUpdateSnapshots)
        XCTAssertEqual(outcome.configurations.map(\.name), ["ToolApplication"])
    }

    func testWorkspaceDefaultsMavenSettingsWhenOptionAbsent() throws {
        let file = Fixtures.url("MavenSingleProject").appendingPathComponent(".idea/workspace.xml")
        let outcome = try WorkspaceRunConfigurationParser.parseOutcome(fileURL: file)
        XCTAssertFalse(outcome.mavenSettings.alwaysUpdateSnapshots)
        XCTAssertEqual(outcome.configurations.count, 1)
    }

    func testMultiProjectWorkspace() throws {
        let file = Fixtures.url("MavenMultiProject").appendingPathComponent(".idea/workspace.xml")
        let configs = try WorkspaceRunConfigurationParser.parse(fileURL: file)
        let names = Set(configs.map(\.name))

        XCTAssertEqual(names, ["TenantApplication", "OrphanApp", "GatewayApplication"])

        let tenant = try XCTUnwrap(configs.first { $0.name == "TenantApplication" })
        XCTAssertEqual(tenant.environmentVariables["JSON_ENV"], "{\"a\":1}")
        XCTAssertEqual(tenant.mainClass, "com.example.tenant.TenantApplication")
    }
}
