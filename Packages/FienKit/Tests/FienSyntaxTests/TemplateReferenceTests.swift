import Foundation
import Testing
@testable import FienSyntax

/// `TemplateNavigation.reference`: the keyword must be a whole word right before the string.
@Suite struct TemplateReferenceTests {
    /// The reference at the middle of the first quoted string's content.
    private func ref(_ grammar: String, _ line: String, quote n: Int = 0) -> String? {
        let bytes = Array(line.utf8)
        let quotes = bytes.indices.filter { bytes[$0] == 34 || bytes[$0] == 39 }
        let open = quotes[n * 2], close = quotes[n * 2 + 1]
        return TemplateNavigation.reference(grammar: grammar, line: line, column: (open + 1 + close) / 2)
    }

    @Test func keywordImmediatelyBeforeString() {
        #expect(ref("htmldjango", #"{% extends "base.html" %}"#) == "base.html")
        #expect(ref("htmldjango", #"{%- include 'nav.html' -%}"#) == "nav.html")
        #expect(ref("htmldjango", #"{%-include 'nav.html' -%}"#) == "nav.html")
        #expect(ref("jinja", #"{% from "macros.html" import field %}"#) == "macros.html")
        #expect(ref("jinja", #"{% import "forms.html" as forms %}"#) == "forms.html")
        #expect(ref("twig", #"{{ include('card.twig') }}"#) == "card.twig")
        #expect(ref("twig", #"{% use "blocks.html" %}"#) == "blocks.html")
        #expect(ref("twig", #"{% include ['a.html', 'b.html'] %}"#, quote: 1) == "b.html")
        #expect(ref("blade", #"@extends('layouts.app')"#) == "layouts.app")
        #expect(ref("blade", #"@include( 'partials.nav' )"#) == "partials.nav")
        #expect(ref("liquid", #"{% render 'product-card' %}"#) == "product-card")
        #expect(ref("erb", #"<%= render "form" %>"#) == "form")
        #expect(ref("erb", #"<%= render partial: "shared/nav" %>"#) == "shared/nav")
        #expect(ref("erb", #"<%= render :partial => 'shared/nav' %>"#) == "shared/nav")
        #expect(ref("gotmpl", #"{{ template "header" . }}"#) == "header")
        #expect(ref("ejs", #"<%- include('header') %>"#) == "header")
    }

    @Test func keywordElsewhereOnTheLineDoesNotCount() {
        // "use" inside "user", "include" earlier on the line, a keyword as part of a longer word.
        #expect(ref("twig", #"{{ user.name ~ "x.html" }}"#) == nil)
        #expect(ref("htmldjango", #"{% include "a.html" %} <a href="b.html">"#, quote: 1) == nil)
        #expect(ref("htmldjango", #"{{ rendered "x.html" }}"#) == nil)
        #expect(ref("htmldjango", #"{{ user_template "x.html" }}"#) == nil)
        #expect(ref("htmldjango", ##"<div hx-include="#form">"##) == nil)
        #expect(ref("htmldjango", #"{{ extends_count }} "x.html""#) == nil)
        #expect(ref("blade", #"@include('a') {{ $title ?? 'b' }}"#, quote: 1) == nil)
    }

    @Test func documentRelativeCandidates() {
        let doc = "/p/views/users/show.html.erb"
        let erb = TemplateNavigation.documentRelativeCandidates(grammar: "erb", name: "form", documentPath: doc)
        #expect(erb.first == "/p/views/users/_form.html.erb")
        let up = TemplateNavigation.documentRelativeCandidates(grammar: "htmldjango", name: "../layouts/base.html",
                                                               documentPath: "/p/templates/pages/a.html")
        #expect(up == ["/p/templates/layouts/base.html"])
        let dot = TemplateNavigation.documentRelativeCandidates(grammar: "ejs", name: "./header", documentPath: "/p/views/index.ejs")
        #expect(dot.first == "/p/views/header.ejs")
        #expect(TemplateNavigation.documentRelativeCandidates(grammar: "ejs", name: "x", documentPath: "").isEmpty)
    }
}
